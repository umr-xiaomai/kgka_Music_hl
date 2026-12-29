import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../core/api_client.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../adaptive_layout.dart';
import '../design_tokens.dart';
import '../widgets/app_feedback.dart';
import '../widgets/app_section.dart';
import '../widgets/artwork.dart';
import '../widgets/mini_player.dart';
import 'artist_detail_page.dart';

/// 全部歌手页（`/singer/list`）。
///
/// 一次接口同时给出名单与筛选项：地区 / 性别两行 chips，下面是「热门」与
/// 各字母的分组条，网格里只展示当前选中的那一组。
///
/// - 响应约 500KB，解析后按 `(sextype, type)` 缓存在内存里，同一次页面生命
///   周期内切回已加载过的筛选不再请求；
/// - 切换筛选时保留上一份名单并显示轻量 loading，快速连点时用请求序号丢弃
///   迟到的响应，避免旧筛选结果覆盖新筛选；
/// - 「音乐人」筛选项实测无效（`/singer/list` 不认 musician 参数），加载时
///   直接剔除，不显示成点不动的按钮。
class SingerListPage extends StatefulWidget {
  const SingerListPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;

  @override
  State<SingerListPage> createState() => _SingerListPageState();
}

/// 一次筛选组合：性别（sextype）与地区（type）。
class _SingerFilter {
  const _SingerFilter({this.sexType = 0, this.type = 0});

  final int sexType;
  final int type;

  @override
  bool operator ==(Object other) =>
      other is _SingerFilter && other.sexType == sexType && other.type == type;

  @override
  int get hashCode => Object.hash(sexType, type);
}

/// 一次成功响应的可用内容，供内存缓存复用。
class _SingerListData {
  const _SingerListData({
    required this.groups,
    required this.types,
    required this.sexTypes,
  });

  final List<SingerListGroup> groups;

  /// 已剔除「音乐人」等无效筛选项的地区选项。
  final List<SingerFilterOption> types;
  final List<SingerFilterOption> sexTypes;
}

class _SingerListPageState extends State<SingerListPage> {
  /// 首屏「热门」分组的歌手数量（接口 `hotsize`）。
  static const _hotSize = 15;

  final _cache = <_SingerFilter, _SingerListData>{};

  var _filter = const _SingerFilter();
  var _types = const <SingerFilterOption>[];
  var _sexTypes = const <SingerFilterOption>[];
  var _groups = const <SingerListGroup>[];
  String? _selectedGroupTitle;

  var _loading = true;
  String? _error;

  /// 请求代次：筛选快速切换时丢弃过期响应。
  var _serial = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load(_filter));
  }

  SingerListGroup? get _selectedGroup {
    for (final group in _groups) {
      if (group.title == _selectedGroupTitle) return group;
    }
    return _groups.isEmpty ? null : _groups.first;
  }

  Future<void> _load(_SingerFilter filter, {bool force = false}) async {
    final serial = ++_serial;
    final cached = _cache[filter];
    if (cached != null && !force) {
      setState(() {
        _filter = filter;
        _applyData(cached);
        _loading = false;
        _error = null;
      });
      return;
    }
    setState(() {
      _filter = filter;
      _loading = true;
      _error = null;
    });
    try {
      final result = await widget.api.singerList(
        sextype: filter.sexType,
        type: filter.type,
        hotsize: _hotSize,
      );
      if (!mounted || serial != _serial) return;
      final data = _SingerListData(
        groups: result.groups,
        // 实测 `/singer/list` 不支持「音乐人」筛选，不把它显示成可点选项。
        types: result.types.where((option) => !option.isMusician).toList(),
        sexTypes: result.sexTypes,
      );
      _cache[filter] = data;
      setState(() {
        _applyData(data);
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted || serial != _serial) return;
      // 失败时清掉上一份名单：它属于别的筛选，留着会张冠李戴。
      setState(() {
        _groups = const [];
        _selectedGroupTitle = null;
        _loading = false;
        _error = _describeError(error);
      });
    }
  }

  /// 把一份结果写进界面状态；选项缺失（如首次之外的空 `enu_list`）沿用旧值。
  void _applyData(_SingerListData data) {
    _groups = data.groups;
    if (data.types.isNotEmpty) _types = data.types;
    if (data.sexTypes.isNotEmpty) _sexTypes = data.sexTypes;
    final titles = data.groups.map((group) => group.title);
    if (_selectedGroupTitle == null || !titles.contains(_selectedGroupTitle)) {
      _selectedGroupTitle = data.groups.isEmpty
          ? null
          : data.groups.first.title;
    }
  }

  String _describeError(Object error) => switch (error) {
    http.ClientException() => '无法连接，请检查网络',
    TimeoutException() => '请求超时，请检查网络后重试',
    ApiException(statusCode: 401 || 403) => '歌手列表请求被拒绝',
    ApiException(statusCode: null, :final message) => message,
    _ => '歌手列表暂时不可用',
  };

  void _selectFilter({int? sexType, int? type}) {
    final next = _SingerFilter(
      sexType: sexType ?? _filter.sexType,
      type: type ?? _filter.type,
    );
    if (next == _filter) return;
    unawaited(_load(next));
  }

  void _selectGroup(String title) {
    if (_selectedGroupTitle == title) return;
    setState(() => _selectedGroupTitle = title);
  }

  Future<void> _refresh() => _load(_filter, force: true);

  void _openSinger(SingerListItem singer) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ArtistDetailPage(
          api: widget.api,
          auth: widget.auth,
          artist: singer.toArtistRef(),
          player: widget.player,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      appBar: AppBar(centerTitle: false, title: const Text('全部歌手')),
      body: AdaptiveContentPadding(
        child: Stack(
          children: [
            Positioned.fill(child: _buildBody(context)),
            Positioned(
              left: 0,
              right: 0,
              bottom: bottomInset + AppLayout.miniPlayerGap,
              child: MiniPlayer(player: widget.player, auth: widget.auth),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _refresh,
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          if (_types.isNotEmpty || _sexTypes.isNotEmpty)
            SliverToBoxAdapter(child: _buildFilters()),
          ..._buildContent(context),
        ],
      ),
    );
  }

  Widget _buildFilters() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_types.isNotEmpty)
          _FilterRow(
            label: '地区',
            options: _types,
            selectedKey: _filter.type,
            onSelected: (key) => _selectFilter(type: key),
          ),
        if (_sexTypes.isNotEmpty)
          _FilterRow(
            label: '性别',
            options: _sexTypes,
            selectedKey: _filter.sexType,
            onSelected: (key) => _selectFilter(sexType: key),
          ),
      ],
    );
  }

  List<Widget> _buildContent(BuildContext context) {
    if (_error case final message?) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: AppErrorView(
            title: '歌手列表加载失败',
            message: message,
            onRetry: () => unawaited(_load(_filter, force: true)),
          ),
        ),
      ];
    }
    if (_groups.isEmpty) {
      if (_loading) {
        return const [
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(18, 72, 18, 0),
              child: Center(
                child: SizedBox.square(
                  dimension: 24,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                ),
              ),
            ),
          ),
        ];
      }
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: AppEmptyState(
            icon: Icons.person_search_rounded,
            title: '没有找到歌手',
            subtitle: '换一个筛选条件试试',
          ),
        ),
      ];
    }
    final group = _selectedGroup;
    if (group == null) return const [];
    return [
      SliverToBoxAdapter(child: _buildGroupSelector()),
      SliverToBoxAdapter(child: _buildGroupHeader(context, group)),
      if (group.singers.isEmpty)
        const SliverFillRemaining(
          hasScrollBody: false,
          child: AppEmptyState(
            icon: Icons.person_search_rounded,
            title: '没有找到歌手',
            subtitle: '换一个筛选条件试试',
          ),
        )
      else
        _buildGrid(context, group.singers),
      SliverToBoxAdapter(
        child: SizedBox(
          height:
              MediaQuery.paddingOf(context).bottom +
              AppLayout.miniPlayerHeight +
              AppLayout.miniPlayerGap +
              AppSpacing.xl,
        ),
      ),
    ];
  }

  /// 「热门」与各字母的分组选择条，只展示接口实际返回的分组。
  Widget _buildGroupSelector() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
      child: Row(
        children: [
          for (var i = 0; i < _groups.length; i++) ...[
            if (i > 0) const SizedBox(width: 6),
            _OptionChip(
              label: _groups[i].title,
              selected: _groups[i].title == _selectedGroupTitle,
              onTap: () => _selectGroup(_groups[i].title),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGroupHeader(BuildContext context, SingerListGroup group) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
      child: AppSectionHeader(
        title: group.title,
        subtitle: '共 ${group.singers.length} 位歌手',
        action: _loading
            ? const SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
      ),
    );
  }

  Widget _buildGrid(BuildContext context, List<SingerListItem> singers) {
    final size = MediaQuery.sizeOf(context);
    final columns = AdaptiveLayout.gridColumnsFor(context, minItemWidth: 150);
    final horizontalPadding = size.width >= 560 ? 24.0 : 16.0;
    const crossSpacing = 14.0;
    final itemWidth = math.max(
      1.0,
      (size.width - horizontalPadding * 2 - crossSpacing * (columns - 1)) /
          columns,
    );
    final avatarSize = math.min(itemWidth, 140.0);
    final textScaler = MediaQuery.textScalerOf(context);
    // 头像 + 间距 8 + 名字 + 间距 3 + 统计行，留足余量避免大字体溢出。
    final textExtent =
        textScaler.scale(13.5) * 1.6 + textScaler.scale(11.5) * 1.6 + 16;
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(horizontalPadding, 0, horizontalPadding, 0),
      sliver: SliverGrid.builder(
        itemCount: singers.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: crossSpacing,
          mainAxisSpacing: 18,
          mainAxisExtent: avatarSize + textExtent,
        ),
        itemBuilder: (context, index) {
          final singer = singers[index];
          return _SingerCard(
            singer: singer,
            avatarSize: avatarSize,
            onTap: () => _openSinger(singer),
          );
        },
      ),
    );
  }
}

/// 一行筛选：左侧标签 + 可横向滚动的选项 chips。
class _FilterRow extends StatelessWidget {
  const _FilterRow({
    required this.label,
    required this.options,
    required this.selectedKey,
    required this.onSelected,
  });

  final String label;
  final List<SingerFilterOption> options;
  final int selectedKey;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        children: [
          const SizedBox(width: 18),
          SizedBox(
            width: 32,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                label,
                maxLines: 1,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(right: 18),
              child: Row(
                children: [
                  for (var i = 0; i < options.length; i++) ...[
                    if (i > 0) const SizedBox(width: 6),
                    _OptionChip(
                      label: options[i].label,
                      selected: options[i].key == selectedKey,
                      onTap: () => onSelected(options[i].key),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 胶囊筛选 chip，沿用主题里的 chipTheme（黑白胶囊、无勾选图标）。
class _OptionChip extends StatelessWidget {
  const _OptionChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ChoiceChip(
      label: Text(label, maxLines: 1),
      selected: selected,
      onSelected: (_) => onTap(),
      showCheckmark: false,
      labelStyle: Theme.of(context).textTheme.labelMedium?.copyWith(
        fontSize: 12.5,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        color: selected ? colorScheme.onSurface : colorScheme.onSurfaceVariant,
      ),
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
  }
}

/// 歌手卡片：圆形头像 + 名字 + 统计副行。
class _SingerCard extends StatelessWidget {
  const _SingerCard({
    required this.singer,
    required this.avatarSize,
    required this.onTap,
  });

  final SingerListItem singer;
  final double avatarSize;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final meta = _singerMetaText(singer);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.lg),
      child: Column(
        children: [
          Artwork(
            url: singer.avatarUrl,
            size: avatarSize,
            borderRadius: avatarSize / 2,
            icon: Icons.person_rounded,
          ),
          const SizedBox(height: 8),
          Text(
            singer.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              meta,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 歌手卡片的统计副行，与搜索结果里的歌手行写法一致，缺失项省略。
String _singerMetaText(SingerListItem singer) {
  final parts = [
    if ((singer.songCount ?? 0) > 0) '${singer.songCount} 首歌曲',
    if ((singer.albumCount ?? 0) > 0) '${singer.albumCount} 张专辑',
  ];
  if (parts.isEmpty) {
    final fans = singer.fansCount ?? 0;
    if (fans > 0) {
      parts.add(
        fans >= 10000 ? '${(fans / 10000).toStringAsFixed(1)} 万粉丝' : '$fans 粉丝',
      );
    }
  }
  return parts.join(' · ');
}
