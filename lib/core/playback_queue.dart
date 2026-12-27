import '../models/music_models.dart';
import 'shuffle_cycle.dart';

String trackKey(Song song) {
  final hash = song.source == SongSource.kugou
      ? song.hash.toLowerCase()
      : song.hash;
  return '${song.source.name}:${hash.isNotEmpty ? hash : asString(song.albumAudioId) ?? song.id}';
}

int trackIndex(List<Song> songs, Song song) {
  final exact = songs.indexOf(song);
  return exact >= 0 ? exact : songs.indexWhere(song.matchesPlaybackTrack);
}

/// anchor 指向本次点播结束后应从哪一首继续。历史回退也要恢复它。
class QueueStep {
  QueueStep(this.song, this.anchor, {this.temporary = false});
  final Song song;
  int anchor;
  final bool temporary;
}

// 与媒体服务共用列表。相同的扁平列表可能对应不同的当前步骤、来源锚点和待播区间。
typedef _MediaQueue = ({
  QueueStep current,
  List<Song> songs,
  int index,
  int pendingCount,
  bool outsideSource,
});

/// 预选与确认分开。只有引擎确认起播，才推进历史、消费点播和随机轮次。
class PlaybackQueue {
  List<Song> source = const [];
  List<Song> pending = const [];
  List<Song> visible = const [];
  final _round = ShuffleCycle<String>();
  final _history = <QueueStep>[];
  int _cursor = -1;
  QueueStep? selected;
  QueueStep? _prepend;

  _MediaQueue? _media;
  final Map<Song, int> _sourceExactIndex = <Song, int>{};
  final Map<String, int> _sourceKeyIndex = <String, int>{};
  bool _sourceHasEmptyHash = false;
  int _selectedVisibleIndex = -1;

  QueueStep? get mediaCurrent => _media?.current;
  QueueStep? get _played => _cursor < 0 ? null : _history[_cursor];
  bool get selectedIsConfirmed =>
      selected != null && identical(selected, _played);
  int get anchor => selected?.anchor ?? -1;
  bool get hasForward => _cursor + 1 < _history.length;
  bool get hasPriority => hasForward || pending.isNotEmpty;

  void _rebuildSourceIndex() {
    _sourceExactIndex.clear();
    _sourceKeyIndex.clear();
    _sourceHasEmptyHash = false;
    for (var i = 0; i < source.length; i++) {
      final song = source[i];
      _sourceExactIndex.putIfAbsent(song, () => i);
      _sourceKeyIndex.putIfAbsent(trackKey(song), () => i);
      if (song.hash.isEmpty) _sourceHasEmptyHash = true;
    }
  }

  int sourceIndexOf(Song song) {
    final exact = _sourceExactIndex[song];
    if (exact != null) return exact;
    final byKey = _sourceKeyIndex[trackKey(song)];
    if (byKey != null && source[byKey].matchesPlaybackTrack(song)) {
      return byKey;
    }
    if (!_sourceHasEmptyHash && song.hash.isNotEmpty) return -1;
    return source.indexWhere(song.matchesPlaybackTrack);
  }

  // 来源刷新可能替换歌曲实例，按曲目标识核对已重映射的位置。
  bool _matchesPosition(Song item, Song song) =>
      item.matchesPlaybackTrack(song) || trackKey(item) == trackKey(song);

  int visibleIndexOf(Song song) {
    final current = selected;
    if (current != null &&
        _matchesPosition(current.song, song) &&
        _selectedVisibleIndex >= 0 &&
        _selectedVisibleIndex < visible.length &&
        _matchesPosition(visible[_selectedVisibleIndex], song)) {
      return _selectedVisibleIndex;
    }
    if (identical(visible, source)) return sourceIndexOf(song);
    return trackIndex(visible, song);
  }

  void reset(List<Song> songs) {
    source = visible = songs;
    _rebuildSourceIndex();
    pending = const [];
    _history.clear();
    _cursor = -1;
    selected = _prepend = null;
    _media = null;
    _selectedVisibleIndex = -1;
    _round.clear();
  }

  void resetShuffle(bool shuffle) {
    _round.clear();
    if (shuffle) {
      _round.reset(source.map(trackKey));
      if (anchor >= 0) _round.consume(trackKey(source[anchor]));
      if (_played != null) _round.consume(trackKey(_played!.song));
    }
  }

  void select(QueueStep step) {
    selected = step;
    visible = source;
    final inSource = _sourcePosition(step);
    if (step.temporary && inSource < 0) {
      final insertAt = step.anchor + 1;
      visible = List.of(source)..insert(insertAt, step.song);
      _selectedVisibleIndex = insertAt;
    } else {
      _selectedVisibleIndex = inSource;
    }
  }

  QueueStep normal(Song song) => QueueStep(song, sourceIndexOf(song));
  QueueStep request(Song song) => QueueStep(song, anchor, temporary: true);

  // 常规曲目按来源和 hash 一次去重。旧记录缺 hash 时沿用单曲的身份回退。
  List<Song> _newTracks(List<Song> songs, Iterable<Song> occupied) {
    if (songs.length == 1) {
      return occupied.any(songs.single.matchesPlaybackTrack) ? const [] : songs;
    }
    final keys = <String>{};
    final withoutHash = <Song>[];
    for (final song in occupied) {
      if (song.hash.isEmpty) {
        withoutHash.add(song);
      } else {
        keys.add(trackKey(song));
      }
    }
    final additions = <Song>[];
    for (final song in songs) {
      if (song.hash.isEmpty) {
        if (occupied.any(song.matchesPlaybackTrack) ||
            additions.any(song.matchesPlaybackTrack)) {
          continue;
        }
      } else if (withoutHash.any(song.matchesPlaybackTrack)) {
        continue;
      }
      if (!keys.add(trackKey(song))) continue;
      if (song.hash.isEmpty) withoutHash.add(song);
      additions.add(song);
    }
    return additions;
  }

  /// 依次排在已有待播项之后。来源中的其他歌曲仍可临时点播。
  int appendPending(List<Song> songs, {required Song current}) {
    final additions = _newTracks(songs, pending.followedBy([current]));
    if (additions.isEmpty) return 0;
    pending = [...pending, ...additions];
    return additions.length;
  }

  /// 仅扩展来源尾部。临时当前曲和待播项不转为来源曲，原锚点不移动。
  int appendSource(List<Song> songs, {required bool shuffle}) {
    final additions = _newTracks(songs, visible.followedBy(pending));
    if (additions.isEmpty) return 0;
    _applySource(
      [...source, ...additions],
      shuffle: shuffle,
      isAlive: (_) => true,
      remap: (at) => at,
    );
    return additions.length;
  }

  /// 将应用内展示下标还原为来源步骤。待播临时曲只在当前曲展示时外插一项，
  /// 其后的来源下标需要扣除这一个插入位置。
  QueueStep? stepAt(int index) {
    if (index < 0 || index >= visible.length) return null;
    if (!identical(visible, source) && index == _selectedVisibleIndex) {
      final current = selected;
      if (current?.temporary == true) return current;
    }
    var sourceIndex = index;
    if (!identical(visible, source) && index > _selectedVisibleIndex) {
      sourceIndex--;
    }
    if (sourceIndex < 0 || sourceIndex >= source.length) return null;
    return QueueStep(source[sourceIndex], sourceIndex);
  }

  // 同一对象在来源里也可能占多个位置。普通步骤优先使用点中的位置。
  int _sourcePosition(QueueStep step) {
    final at = step.anchor;
    if (!step.temporary &&
        at >= 0 &&
        at < source.length &&
        _matchesPosition(source[at], step.song)) {
      return at;
    }
    return sourceIndexOf(step.song);
  }

  /// 加载成功才切换到选中的步骤。单独编辑沿用上次发布的步骤，
  /// 无法定位时保留原列表和插入区间。列表去重不代表步骤没有改变。
  ({List<Song> songs, int index}) mediaQueue(QueueStep? current) {
    if (current == null) return (songs: visible, index: -1);
    final selectedStep = selected;
    final useVisible =
        selectedStep != null &&
        _matchesPosition(current.song, selectedStep.song) &&
        current.anchor == selectedStep.anchor &&
        current.temporary == selectedStep.temporary;
    final base = useVisible ? visible : source;
    final index = useVisible
        ? visibleIndexOf(current.song)
        : _sourcePosition(current);
    if (index < 0) return (songs: base, index: index);
    final songs = pending.isEmpty
        ? base
        : (List.of(base)..insertAll(
            index + 1,
            pending.where((song) => !current.song.matchesPlaybackTrack(song)),
          ));
    _media = (
      current: current,
      songs: songs,
      index: index,
      pendingCount: songs.length - base.length,
      outsideSource: !identical(base, source),
    );
    return (songs: songs, index: index);
  }

  QueueStep? mediaStep(int index) {
    final media = _media;
    if (media == null || index < 0 || index >= media.songs.length) return null;
    final song = media.songs[index];
    if (index == media.index) {
      // 来源曲被删除，或未起播的临时曲已离开展示并被移出待播，都不能复活。
      if (media.outsideSource) {
        final selectedSong = selected?.song;
        if (!(selectedSong != null && _matchesPosition(selectedSong, song)) &&
            !pending.any((item) => _matchesPosition(item, song)) &&
            !_history.contains(media.current)) {
          return null;
        }
      } else {
        final anchor = media.current.anchor;
        if (anchor < 0 ||
            anchor >= source.length ||
            !_matchesPosition(source[anchor], song) ||
            !_matchesPosition(media.current.song, song)) {
          return null;
        }
      }
      return media.current;
    }
    var at = index;
    if (index > media.index) {
      if (index <= media.index + media.pendingCount) {
        if (!pending.any((item) => _matchesPosition(item, song))) return null;
        return QueueStep(song, media.current.anchor, temporary: true);
      }
      at -= media.pendingCount + (media.outsideSource ? 1 : 0);
    }
    // 旧列表仍在系统中时，删除或来源刷新可能移动来源位置。按曲目标识
    // 重新定位，不能只接受仍在来源中的原对象。
    if (at >= source.length || !_matchesPosition(source[at], song)) {
      final moved = sourceIndexOf(song);
      if (moved < 0) return null;
      at = moved;
    }
    return QueueStep(song, at);
  }

  bool confirm(Song song) {
    final step = selected;
    if (step == null ||
        !_matchesPosition(step.song, song) ||
        identical(step, _played)) {
      return false;
    }
    final existing = _history.indexOf(step);
    // 回退只浏览历史，前进到已点播的同曲则兑现待播。
    if (existing < 0 || existing > _cursor) {
      final queued = pending.indexWhere(song.matchesPlaybackTrack);
      if (queued >= 0) pending = List.of(pending)..removeAt(queued);
    }
    if (existing >= 0) {
      _cursor = existing;
    } else {
      _round.consume(trackKey(song));
      if (identical(step, _prepend)) {
        _history.insert(0, step);
        _cursor = 0;
      } else {
        _history.length = _cursor + 1;
        _history.add(step);
        _cursor++;
      }
      // 长时间后台运行也限制历史体积。
      if (_history.length > 500) {
        _history.removeAt(_cursor == 0 ? _history.length - 1 : 0);
        if (_cursor > 0) _cursor--;
      }
    }
    _prepend = null;
    return true;
  }

  // 只有已从可编辑列表消失的临时前进记录才可自动跳过。
  bool discardMissingForward(QueueStep step) {
    if (!hasForward ||
        !identical(_history[_cursor + 1], step) ||
        !step.temporary ||
        trackIndex(visible, step.song) >= 0 ||
        pending.any(step.song.matchesPlaybackTrack)) {
      return false;
    }
    _history.removeAt(_cursor + 1);
    return true;
  }

  QueueStep? next({required bool shuffle, required bool fm}) {
    if (hasForward) return _history[_cursor + 1];
    if (pending.isNotEmpty) return request(pending.first);
    return _neighbor(1, shuffle: shuffle, fm: fm);
  }

  QueueStep? previous({required bool shuffle, required bool fm}) {
    if (_played != null && !identical(selected, _played)) return _played;
    if (_cursor > 0) return _history[_cursor - 1];
    return _prepend = _neighbor(-1, shuffle: shuffle, fm: fm);
  }

  QueueStep? _neighbor(
    int direction, {
    required bool shuffle,
    required bool fm,
  }) {
    if (source.isEmpty) return null;
    final current = selected?.song;
    if (shuffle && !fm) {
      final key = _round.preview(
        current: current == null ? null : trackKey(current),
      );
      if (key == null) return null;
      final index = _sourceKeyIndex[key];
      if (index != null) return QueueStep(source[index], index);
      return normal(source.firstWhere((song) => trackKey(song) == key));
    }
    var index = anchor + direction;
    if (fm && (index < 0 || index >= source.length)) return null;
    index %= source.length;
    // 点播了原歌单的相邻曲目，回到原顺序时不连续重复。
    if (selected?.temporary == true &&
        source.length > 1 &&
        source[index].matchesPlaybackTrack(current!)) {
      index += direction;
      if (fm && (index < 0 || index >= source.length)) return null;
      index %= source.length;
    }
    if (direction < 0 && source.length == 1 && selected?.temporary != true) {
      return null;
    }
    return QueueStep(source[index], index);
  }

  /// 单删时已知移除的是哪一次出现。被删位置的临时步骤锚到前一首。
  void removeSourceAt(int index, {required bool shuffle}) {
    _applySource(
      List.of(source)..removeAt(index),
      shuffle: shuffle,
      isAlive: (at) => at != index,
      remap: (at) => at < index ? at : at - 1,
    );
  }

  /// 仅更新来源。删除锚点后从原先的后一首继续。
  void replaceSource(List<Song> songs, {required bool shuffle}) {
    final old = source;
    final exactTargets = <Song, List<int>>{};
    final keyTargets = <String, List<int>>{};
    for (var i = 0; i < songs.length; i++) {
      exactTargets.putIfAbsent(songs[i], () => []).add(i);
      keyTargets.putIfAbsent(trackKey(songs[i]), () => []).add(i);
    }
    final exactSeen = <Song, int>{};
    final keySeen = <String, int>{};
    final remappedAnchor = List<int>.filled(old.length, -1);
    final alive = List<bool>.filled(old.length, false);
    var lastAlive = -1;
    for (var i = 0; i < old.length; i++) {
      final song = old[i];
      final exactRank = exactSeen.update(
        song,
        (rank) => rank + 1,
        ifAbsent: () => 0,
      );
      final key = trackKey(song);
      final keyRank = keySeen.update(
        key,
        (rank) => rank + 1,
        ifAbsent: () => 0,
      );
      final exact = exactTargets[song];
      final byKey = keyTargets[key];
      final idx = exact != null
          ? (exactRank < exact.length ? exact[exactRank] : -1)
          : (byKey != null && keyRank < byKey.length ? byKey[keyRank] : -1);
      if (idx >= 0) {
        alive[i] = true;
        lastAlive = idx;
      }
      remappedAnchor[i] = lastAlive;
    }
    _applySource(
      songs,
      shuffle: shuffle,
      isAlive: (at) => alive[at],
      remap: (at) => remappedAnchor[at],
    );
  }

  void _applySource(
    List<Song> songs, {
    required bool shuffle,
    required bool Function(int) isAlive,
    required int Function(int) remap,
  }) {
    var write = 0;
    var nextCursor = _cursor;
    for (var i = 0; i < _history.length; i++) {
      final step = _history[i];
      final oldAnchor = step.anchor;
      final missing =
          oldAnchor < 0 || oldAnchor >= source.length || !isAlive(oldAnchor);
      if (!step.temporary && missing) {
        if (i <= _cursor) nextCursor--;
        continue;
      }
      _history[write++] = step;
    }
    _history.length = write;
    _cursor = nextCursor;
    for (final step in {..._history, ?selected, ?mediaCurrent}) {
      final oldAnchor = step.anchor;
      step.anchor = (oldAnchor >= 0 && oldAnchor < source.length)
          ? remap(oldAnchor)
          : -1;
    }
    source = visible = songs;
    _rebuildSourceIndex();
    if (selected != null) {
      select(selected!);
    } else {
      _selectedVisibleIndex = -1;
    }
    if (shuffle) {
      _round.reconcile(songs.map(trackKey));
      if (_played != null) _round.consume(trackKey(_played!.song));
    }
  }

  Map<String, dynamic> snapshot() {
    Map<String, dynamic> encode(QueueStep step) => {
      'at': step.anchor,
      if (step.temporary) 'request': step.song.toCache(),
    };
    return {
      'pending': pending.map((s) => s.toCache()).toList(),
      'history': _history.map(encode).toList(),
      'cursor': _cursor,
      if (selected != null) 'selection': encode(selected!),
      if (selected != null) 'historyIndex': _history.indexOf(selected!),
      'remaining': _round.remaining.toList(),
    };
  }

  void restore(
    List<Song> songs,
    Song song,
    Map<String, dynamic> data, {
    required bool shuffle,
  }) {
    reset(songs);
    QueueStep? decode(Object? value) {
      final map = asMap(value);
      final at = asInt(map['at']);
      if (at == null || at < -1 || at >= source.length) return null;
      final request = map['request'];
      if (request is Map<String, dynamic>) {
        final item = Song.fromCache(request);
        if (item.hash.isNotEmpty) return QueueStep(item, at, temporary: true);
      }
      return at < 0 ? null : QueueStep(source[at], at);
    }

    pending = asList(data['pending'])
        .whereType<Map<String, dynamic>>()
        .map(Song.fromCache)
        .where((s) => s.hash.isNotEmpty)
        .toList();
    _history.addAll(asList(data['history']).map(decode).whereType<QueueStep>());
    _cursor = (asInt(data['cursor']) ?? -1).clamp(-1, _history.length - 1);
    final index = asInt(data['historyIndex']) ?? -1;
    final step = index >= 0 && index < _history.length
        ? _history[index]
        : decode(data['selection']);
    if (step != null && step.song.matchesPlaybackTrack(song)) {
      select(step);
    } else {
      if (sourceIndexOf(song) < 0) {
        source = [...source, song];
        _rebuildSourceIndex();
      }
      select(normal(song));
      confirm(song);
    }
    if (shuffle && data['remaining'] is List) {
      _round.reconcile(
        source.map(trackKey),
        restored: asList(data['remaining']).whereType<String>(),
      );
    } else {
      resetShuffle(shuffle);
    }
  }
}
