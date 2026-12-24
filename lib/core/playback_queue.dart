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
  final Map<Song, int> _sourceExactIndex = <Song, int>{};
  final Map<String, int> _sourceKeyIndex = <String, int>{};
  bool _sourceHasEmptyHash = false;
  int _selectedVisibleIndex = -1;

  QueueStep? get _played => _cursor < 0 ? null : _history[_cursor];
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

  int visibleIndexOf(Song song) {
    final current = selected;
    if (current != null &&
        identical(current.song, song) &&
        _selectedVisibleIndex >= 0 &&
        _selectedVisibleIndex < visible.length &&
        identical(visible[_selectedVisibleIndex], song)) {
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
    final inSource = sourceIndexOf(step.song);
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

  // 系统媒体会话只接收一张扁平列表。发布和点击共用相同的插入位置及过滤规则。
  List<Song> get _mediaPending => pending
      .where((song) => selected?.song.matchesPlaybackTrack(song) != true)
      .toList(growable: false);

  List<Song> mediaQueue(int currentIndex) => pending.isEmpty
      ? visible
      : (List.of(visible)..insertAll(currentIndex + 1, _mediaPending));

  QueueStep? mediaStep(int index, int currentIndex) {
    if (index < 0) return null;
    if (index == currentIndex) return selected;
    if (index > currentIndex && pending.isNotEmpty) {
      final inserted = _mediaPending;
      final offset = index - currentIndex - 1;
      if (offset < inserted.length) return request(inserted[offset]);
      index -= inserted.length;
    }
    return index < visible.length ? normal(visible[index]) : null;
  }

  bool confirm(Song song) {
    final step = selected;
    if (step == null ||
        !identical(step.song, song) ||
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

  /// 仅更新来源。删除锚点后从原先的后一首继续。
  void replaceSource(List<Song> songs, {required bool shuffle}) {
    final old = source;
    final indices = <String, int>{
      for (var i = songs.length - 1; i >= 0; i--) trackKey(songs[i]): i,
    };
    final exact = <Song, int>{
      for (var i = 0; i < songs.length; i++) songs[i]: i,
    };
    int locate(Song song) => exact[song] ?? indices[trackKey(song)] ?? -1;
    final remappedAnchor = List<int>.filled(old.length, -1);
    var lastAlive = -1;
    for (var i = 0; i < old.length; i++) {
      final idx = locate(old[i]);
      if (idx >= 0) lastAlive = idx;
      remappedAnchor[i] = lastAlive;
    }
    for (final step in {..._history, ?selected}) {
      final oldAnchor = step.anchor;
      step.anchor = (oldAnchor >= 0 && oldAnchor < remappedAnchor.length)
          ? remappedAnchor[oldAnchor]
          : -1;
    }
    var write = 0;
    var nextCursor = _cursor;
    for (var i = 0; i < _history.length; i++) {
      final step = _history[i];
      if (!step.temporary && locate(step.song) < 0) {
        if (i <= _cursor) nextCursor--;
        continue;
      }
      _history[write++] = step;
    }
    _history.length = write;
    _cursor = nextCursor;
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
