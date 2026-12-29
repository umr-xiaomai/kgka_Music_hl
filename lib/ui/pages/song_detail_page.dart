import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../design_tokens.dart';
import '../widgets/app_section.dart';
import '../widgets/retryable_network_image.dart';
import 'similar_songs_page.dart';

/// 打开歌曲详细信息页（与「查看评论」同层级，从歌曲操作弹层进入）。
///
/// [auth] / [player] 可选：传入后才展示「相似歌曲」入口，未传时保持旧行为。
void openSongDetailPage(
  BuildContext context,
  Song song, {
  MusicApi? api,
  AuthController? auth,
  PlayerController? player,
}) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) =>
          SongDetailPage(song: song, api: api, auth: auth, player: player),
    ),
  );
}

/// 歌曲详细信息页。
///
/// 版式沿用项目里列表页那一套：分组卡片 + [ListTile]（左图标、右文字），
/// 与歌曲操作弹层里的条目视觉一致。信息分三组，各自独立成卡。
///
/// 各入口解析出的 [Song] 完整度不同（私人 FM / 排行榜 / 云盘等入口不带
/// 专辑与发行信息），所以进入页面后会按 hash 再补取一次详情，拿到就替换，
/// 拿不到就继续用列表里的字段兜底，保证任何入口点进来都能看到信息。
///
/// 酷狗且有数字 `album_audio_id` 的曲目还会静默补取收藏数与跨平台成绩单，
/// [auth] / [player] 齐全时额外提供「相似歌曲」入口；这些附加信息失败不影响
/// 基本信息展示。
class SongDetailPage extends StatefulWidget {
  const SongDetailPage({
    super.key,
    required this.song,
    this.api,
    this.auth,
    this.player,
  });

  final Song song;
  final MusicApi? api;
  final AuthController? auth;
  final PlayerController? player;

  @override
  State<SongDetailPage> createState() => _SongDetailPageState();
}

class _SongDetailPageState extends State<SongDetailPage> {
  late Song _song;
  int? _favoriteCount;
  SongRanking? _ranking;

  /// 扩展信息只请求一次（补取详情后还会再调用 [_loadExtras]）。
  bool _extrasRequested = false;

  @override
  void initState() {
    super.initState();
    _song = widget.song;
    _loadDetail();
    _loadExtras();
  }

  /// 只有酷狗且带数字 `album_audio_id` 的曲目才有扩展数据。
  String? _albumAudioIdOf(Song song) {
    if (song.source != SongSource.kugou) return null;
    if (!song.hasNumericAlbumAudioId) return null;
    return song.albumAudioId;
  }

  /// 收藏数与成绩单互不依赖，并发拉取；任一失败都静默忽略。
  ///
  /// 入口没带 `album_audio_id` 时先跳过，等 [_loadDetail] 补齐后再取一次。
  void _loadExtras() {
    if (_extrasRequested) return;
    final api = widget.api;
    final albumAudioId = _albumAudioIdOf(_song);
    if (api == null || albumAudioId == null) return;
    _extrasRequested = true;
    unawaited(_loadFavoriteCount(api, albumAudioId));
    unawaited(_loadRanking(api, albumAudioId));
  }

  Future<void> _loadFavoriteCount(MusicApi api, String albumAudioId) async {
    try {
      final counts = await api.favoriteCounts([albumAudioId]);
      final count = counts[albumAudioId];
      if (!mounted || count == null || count < 0) return;
      setState(() => _favoriteCount = count);
    } catch (_) {
      // 收藏数是附加信息，拿不到就不显示这一行
    }
  }

  Future<void> _loadRanking(MusicApi api, String albumAudioId) async {
    try {
      final ranking = await api.songRanking(albumAudioId);
      if (!mounted || ranking == null || ranking.isEmpty) return;
      setState(() => _ranking = ranking);
    } catch (_) {
      // 成绩单加载失败不打扰基本信息
    }
  }

  Future<void> _loadDetail() async {
    final api = widget.api;
    final original = widget.song;
    if (api == null) return;
    // 网易云 / 本地歌曲的字段在入口处已经齐全，接口也补不了，直接展示
    if (original.source != SongSource.kugou) return;
    // 字段齐了就不用再请求
    if (_isComplete(original)) return;
    try {
      final detail = await api.songDetail(original);
      if (!mounted || detail == null) return;
      setState(() => _song = _merge(original, detail));
      // 补取后可能才拿到 album_audio_id，这时再取收藏数与成绩单
      _loadExtras();
    } catch (_) {
      // 补取失败保持列表字段，页面照常展示
    }
  }

  bool _isComplete(Song song) =>
      (song.albumName ?? '').isNotEmpty &&
      song.releaseDate != null &&
      (song.duration ?? Duration.zero) > Duration.zero;

  /// 接口字段优先，接口没给的保留列表里的值。
  Song _merge(Song from, Song detail) {
    return Song(
      id: detail.id.isNotEmpty ? detail.id : from.id,
      title: detail.title.isNotEmpty ? detail.title : from.title,
      artist: detail.artist.isNotEmpty ? detail.artist : from.artist,
      hash: detail.hash.isNotEmpty ? detail.hash : from.hash,
      albumId: detail.albumId ?? from.albumId,
      albumAudioId: detail.albumAudioId ?? from.albumAudioId,
      albumName: (detail.albumName ?? '').isNotEmpty
          ? detail.albumName
          : from.albumName,
      coverUrl: detail.coverUrl ?? from.coverUrl,
      duration: (detail.duration ?? Duration.zero) > Duration.zero
          ? detail.duration
          : from.duration,
      releaseDate: detail.releaseDate ?? from.releaseDate,
      artists: from.artists,
      isCloudDrive: from.isCloudDrive,
      source: from.source,
    );
  }

  @override
  Widget build(BuildContext context) {
    final song = _song;
    final colorScheme = Theme.of(context).colorScheme;
    final ranking = _ranking;
    return Scaffold(
      appBar: AppBar(centerTitle: false, title: const Text('歌曲信息')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.md,
          AppSpacing.lg,
          AppSpacing.xl,
        ),
        children: [
          AppPageTitle(
            eyebrow: '歌曲信息',
            title: song.title,
            subtitle: song.artist,
          ),
          const SizedBox(height: AppSpacing.xl),
          _InfoGroup(
            title: '基本信息',
            tiles: [
              _InfoTile(
                icon: Icons.music_note_rounded,
                label: '歌名',
                value: song.title,
              ),
              _InfoTile(
                icon: Icons.person_rounded,
                label: '歌手',
                value: song.artist,
              ),
              _InfoTile(
                icon: Icons.album_rounded,
                label: '专辑',
                value: _orUnknown(song.albumName),
              ),
              if (_favoriteCount case final count?)
                _InfoTile(
                  icon: Icons.favorite_border_rounded,
                  label: '收藏数',
                  value: _favoriteCountText(count),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          _InfoGroup(
            title: '发行信息',
            tiles: [
              _InfoTile(
                icon: Icons.event_rounded,
                label: '发行日期',
                value: _releaseDateText,
              ),
              _InfoTile(
                icon: Icons.schedule_rounded,
                label: '时长',
                value: _durationText,
              ),
              _InfoTile(
                icon: Icons.source_rounded,
                label: '音源',
                value: _sourceText,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          _InfoGroup(
            title: '音源标识',
            tiles: [
              _InfoTile(
                icon: Icons.tag_rounded,
                label: '歌曲 ID',
                value: song.id,
                copyable: true,
              ),
              _InfoTile(
                icon: Icons.fingerprint_rounded,
                label: 'Hash',
                value: song.hash,
                copyable: true,
              ),
              if ((song.albumId ?? '').isNotEmpty)
                _InfoTile(
                  icon: Icons.album_outlined,
                  label: '专辑 ID',
                  value: song.albumId!,
                  copyable: true,
                ),
            ],
          ),
          if (ranking != null && !ranking.isEmpty) ...[
            const SizedBox(height: AppSpacing.lg),
            _RankingGroup(ranking: ranking),
          ],
          if (_canOpenSimilarSongs) ...[
            const SizedBox(height: AppSpacing.lg),
            const AppSectionHeader(title: '相似歌曲'),
            const SizedBox(height: AppSpacing.sm),
            AppPanel(
              padding: EdgeInsets.zero,
              child: Material(
                type: MaterialType.transparency,
                child: ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 2,
                  ),
                  leading: Icon(
                    Icons.auto_awesome_rounded,
                    color: colorScheme.onSurfaceVariant,
                    size: 20,
                  ),
                  title: Text(
                    'AI 相似推荐',
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  subtitle: Text(
                    '根据当前歌曲推荐相似曲目',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  trailing: Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: colorScheme.onSurfaceVariant.withValues(alpha: .7),
                  ),
                  onTap: _openSimilarSongs,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  bool get _canOpenSimilarSongs {
    final song = _song;
    return song.source == SongSource.kugou &&
        song.hasNumericAlbumAudioId &&
        widget.api != null &&
        widget.player != null;
  }

  void _openSimilarSongs() {
    final api = widget.api;
    final player = widget.player;
    if (api == null || player == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SimilarSongsPage(
          api: api,
          auth: widget.auth,
          player: player,
          song: _song,
        ),
      ),
    );
  }

  /// 收藏数：过万折算成「x.x 万」，避免一长串数字撑破信息行。
  String _favoriteCountText(int count) {
    if (count < 10000) return '$count';
    final text = (count / 10000).toStringAsFixed(1);
    final trimmed = text.endsWith('.0')
        ? text.substring(0, text.length - 2)
        : text;
    return '$trimmed 万';
  }

  String _orUnknown(String? value) =>
      value == null || value.isEmpty ? '未知' : value;

  String get _releaseDateText {
    final date = _song.releaseDate;
    if (date == null) return '未知';
    final month = date.month.toString().padLeft(2, '0');
    final day = date.day.toString().padLeft(2, '0');
    return '${date.year}-$month-$day';
  }

  String get _durationText {
    final duration = _song.duration;
    if (duration == null || duration <= Duration.zero) return '未知';
    final minutes = duration.inMinutes;
    final seconds = duration.inSeconds.remainder(60);
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  String get _sourceText => switch (_song.source) {
    SongSource.kugou => '酷狗音乐',
    SongSource.netease => '网易云音乐',
    SongSource.local => '本地文件',
  };
}

/// 一组信息卡片：分组标题 + 若干 [ListTile]。
class _InfoGroup extends StatelessWidget {
  const _InfoGroup({required this.title, required this.tiles});

  final String title;
  final List<_InfoTile> tiles;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AppSectionHeader(title: title),
        const SizedBox(height: AppSpacing.sm),
        AppPanel(
          padding: EdgeInsets.zero,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < tiles.length; i++) ...[
                tiles[i],
                if (i != tiles.length - 1) const Divider(height: 1, indent: 56),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 单条信息：左图标、右文字，与弹层里的操作条目同款。
class _InfoTile extends StatelessWidget {
  const _InfoTile({
    required this.icon,
    required this.label,
    required this.value,
    this.copyable = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool copyable;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // AppPanel 的底色 DecoratedBox 会遮住 ListTile 的水波纹，框架对这种结构
    // 会断言；垫一层透明 Material 让点击反馈落在面板内部。
    return Material(
      type: MaterialType.transparency,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        leading: Icon(icon, color: colorScheme.onSurfaceVariant, size: 20),
        title: Text(
          label,
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        subtitle: Text(
          value,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        trailing: copyable
            ? Icon(
                Icons.copy_rounded,
                size: 18,
                color: colorScheme.onSurfaceVariant.withValues(alpha: .7),
              )
            : null,
        onTap: copyable
            ? () {
                Clipboard.setData(ClipboardData(text: value));
                ScaffoldMessenger.of(context)
                  ..hideCurrentSnackBar()
                  ..showSnackBar(
                    SnackBar(
                      content: Text('已复制$label'),
                      duration: const Duration(milliseconds: 1200),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
              }
            : null,
      ),
    );
  }
}

/// 歌曲成绩单：按平台列出上榜排名、累计上榜次数与最近上榜日期。
class _RankingGroup extends StatelessWidget {
  const _RankingGroup({required this.ranking});

  final SongRanking ranking;

  @override
  Widget build(BuildContext context) {
    final entries = ranking.entries;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AppSectionHeader(title: '歌曲成绩单', subtitle: ranking.title),
        const SizedBox(height: AppSpacing.sm),
        AppPanel(
          padding: EdgeInsets.zero,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < entries.length; i++) ...[
                _RankingRow(entry: entries[i]),
                if (i != entries.length - 1)
                  const Divider(height: 1, indent: 56),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _RankingRow extends StatelessWidget {
  const _RankingRow({required this.entry});

  final SongRankingEntry entry;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final stats = <String>[
      if ((entry.rankingNum ?? 0) > 0) '第 ${entry.rankingNum} 名',
      if ((entry.rankingTimes ?? 0) > 0) '上榜 ${entry.rankingTimes} 次',
    ];
    final lastTime = entry.lastTime;
    final hasLastTime = lastTime != null && lastTime.isNotEmpty;
    return Material(
      type: MaterialType.transparency,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        leading: _PlatformLogo(url: entry.platformLogo),
        title: Text(
          entry.platformName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              stats.isEmpty ? '暂无上榜明细' : stats.join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (hasLastTime)
              Text(
                '最近上榜 $lastTime',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant.withValues(alpha: .8),
                ),
              ),
          ],
        ),
        isThreeLine: hasLastTime,
      ),
    );
  }
}

/// 平台 logo：远程小图，加载失败或缺失时回退到通用榜单图标。
class _PlatformLogo extends StatelessWidget {
  const _PlatformLogo({required this.url});

  final String? url;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final fallback = Icon(
      Icons.leaderboard_rounded,
      size: 20,
      color: colorScheme.onSurfaceVariant,
    );
    final logo = url;
    return SizedBox.square(
      dimension: 24,
      child: logo == null || logo.isEmpty
          ? fallback
          : ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.xs),
              child: RetryableNetworkImage(
                url: logo,
                width: 24,
                height: 24,
                placeholderBuilder: (_) => fallback,
              ),
            ),
    );
  }
}
