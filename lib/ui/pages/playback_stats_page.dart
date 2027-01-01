import 'package:flutter/material.dart';
import '../widgets/app_feedback.dart';
import '../design_tokens.dart';
import '../widgets/app_section.dart';

import '../../controllers/player_controller.dart';
import '../../services/playback_stats_service.dart';
import '../widgets/toast.dart';
import '../adaptive_layout.dart';

/// 播放统计页面：展示累计播放次数、听歌时长、最常听歌手/歌曲 Top 10。
class PlaybackStatsPage extends StatefulWidget {
  const PlaybackStatsPage({super.key, required this.player});

  final PlayerController player;

  @override
  State<PlaybackStatsPage> createState() => _PlaybackStatsPageState();
}

class _PlaybackStatsPageState extends State<PlaybackStatsPage> {
  Future<PlaybackStats>? _future;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    setState(() {
      _future = widget.player.getPlaybackStats();
    });
  }

  Future<void> _confirmClear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          title: const Text('清空播放统计'),
          content: const Text('确定要清空全部播放统计吗？此操作不可恢复。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('清空'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.player.clearPlaybackStats();
    } catch (_) {
      Toast.error('未能清空播放统计');
      return;
    }
    Toast.success('已清空播放统计');
    if (mounted) _reload();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('播放统计'),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        actions: [
          FutureBuilder<PlaybackStats>(
            future: _future,
            builder: (context, snapshot) {
              final hasData = snapshot.hasData;
              final stats = snapshot.data;
              final hasStats =
                  hasData &&
                  stats != null &&
                  (stats.totalPlays > 0 ||
                      stats.totalListenTime > Duration.zero);
              return IconButton(
                tooltip: '清空统计',
                onPressed: hasStats ? _confirmClear : null,
                icon: const Icon(Icons.delete_sweep_outlined),
              );
            },
          ),
        ],
      ),
      body: AdaptiveContentPadding(
        child: FutureBuilder<PlaybackStats>(
          future: _future,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              return AppErrorView(message: '${snapshot.error}');
            }
            final stats = snapshot.data ?? const PlaybackStats();
            if (stats.totalPlays == 0 &&
                stats.totalListenTime == Duration.zero) {
              return const AppEmptyState(
                icon: Icons.bar_chart_rounded,
                title: '暂无播放统计',
                subtitle: '播放歌曲后会在这里看到统计数据',
              );
            }
            return _StatsContent(stats: stats);
          },
        ),
      ),
    );
  }
}

class _StatsContent extends StatelessWidget {
  const _StatsContent({required this.stats});

  final PlaybackStats stats;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
      children: [
        _SectionHeader(title: '总览'),
        const SizedBox(height: 8),
        _StatsCard(
          children: [
            _StatRow(
              icon: Icons.play_circle_outline_rounded,
              iconColor: Theme.of(context).colorScheme.primary,
              title: '累计播放',
              value: '${stats.totalPlays} 次',
            ),
            const _StatsDivider(),
            _StatRow(
              icon: Icons.timer_outlined,
              iconColor: Theme.of(context).colorScheme.primary,
              title: '累计听歌时长',
              value: stats.formattedListenTime,
            ),
            const _StatsDivider(),
            _StatRow(
              icon: Icons.calendar_today_outlined,
              iconColor: Theme.of(context).colorScheme.primary,
              title: '首次播放',
              value: stats.firstPlayDate == null
                  ? '—'
                  : _formatDate(stats.firstPlayDate!),
            ),
          ],
        ),
        const SizedBox(height: 24),
        _SectionHeader(title: '音质与预取'),
        const SizedBox(height: 8),
        _StatsCard(
          children: [
            _StatRow(
              icon: Icons.high_quality_outlined,
              iconColor: Theme.of(context).colorScheme.primary,
              title: '自动降档次数',
              value: '${stats.adaptiveDowngrades} 次',
            ),
            const _StatsDivider(),
            _StatRow(
              icon: Icons.bolt_outlined,
              iconColor: Theme.of(context).colorScheme.primary,
              title: '下一首预取',
              value: stats.prefetchAttempts == 0
                  ? '尚未预取'
                  : '命中 ${stats.prefetchHits} / ${stats.prefetchAttempts} 次'
                        '（${((stats.prefetchHitRate ?? 0) * 100).round()}%）',
            ),
          ],
        ),
        ...() {
          final topArtists = stats.topArtists;
          if (topArtists.isEmpty) return const <Widget>[];
          return <Widget>[
            const SizedBox(height: 24),
            _SectionHeader(title: '最常听歌手 Top 10'),
            const SizedBox(height: 8),
            _StatsCard(
              children: [
                for (var i = 0; i < topArtists.length; i++) ...[
                  if (i > 0) const _StatsDivider(),
                  _RankRow(
                    rank: i + 1,
                    title: stats.artistLabelFor(topArtists[i].key),
                    count: topArtists[i].value,
                  ),
                ],
              ],
            ),
          ];
        }(),
        ...() {
          final topSongs = stats.topSongs;
          if (topSongs.isEmpty) return const <Widget>[];
          return <Widget>[
            const SizedBox(height: 24),
            _SectionHeader(title: '最常听歌曲 Top 10'),
            const SizedBox(height: 8),
            _StatsCard(
              children: [
                for (var i = 0; i < topSongs.length; i++) ...[
                  if (i > 0) const _StatsDivider(),
                  _RankRow(
                    rank: i + 1,
                    title: stats.songLabelFor(topSongs[i].key),
                    count: topSongs[i].value,
                  ),
                ],
              ],
            ),
          ];
        }(),
      ],
    );
  }

  String _formatDate(DateTime date) {
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: AppSectionHeader(title: title),
    );
  }
}

class _StatsCard extends StatelessWidget {
  const _StatsCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(AppRadius.lg);
    return AppPanel(
      borderRadius: AppRadius.lg,
      padding: EdgeInsets.zero,
      child: ClipRRect(
        borderRadius: radius,
        child: Column(children: children),
      ),
    );
  }
}

class _StatRow extends StatelessWidget {
  const _StatRow({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.value,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: .10),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(icon, size: 19, color: iconColor),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              title,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            value,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w700,
              color: iconColor,
            ),
          ),
        ],
      ),
    );
  }
}

class _RankRow extends StatelessWidget {
  const _RankRow({
    required this.rank,
    required this.title,
    required this.count,
  });

  final int rank;
  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isTop3 = rank <= 3;
    final rankColor = isTop3 ? colorScheme.primary : colorScheme.outline;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: rankColor.withValues(alpha: isTop3 ? .12 : .07),
              borderRadius: BorderRadius.circular(AppRadius.pill),
            ),
            child: Text(
              '$rank',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w800,
                color: rankColor,
              ),
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            '$count 次',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _StatsDivider extends StatelessWidget {
  const _StatsDivider();

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      indent: 62,
      endIndent: 14,
      color: Theme.of(context).colorScheme.outlineVariant.withValues(alpha: .7),
    );
  }
}
