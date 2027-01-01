import 'package:flutter/material.dart';
import '../design_tokens.dart';

import '../../controllers/auth_controller.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../../services/vip_background_task.dart';
import '../adaptive_layout.dart';
import '../widgets/app_section.dart';
import '../widgets/toast.dart';

/// 我的 VIP 信息页。
class VipInfoPage extends StatefulWidget {
  const VipInfoPage({super.key, required this.api, required this.auth});

  final MusicApi api;
  final AuthController auth;

  @override
  State<VipInfoPage> createState() => _VipInfoPageState();
}

class _VipInfoPageState extends State<VipInfoPage> {
  UserVipInfo? _vip;
  VipReceiveHistory? _history;
  var _isLoading = true;
  var _isClaiming = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final results = await Future.wait([
        widget.api.vipDetail(),
        widget.api.vipReceiveHistory(),
      ]);
      if (!mounted) return;
      final vip = results[0] as UserVipInfo;
      final history = results[1] as VipReceiveHistory;
      if (_isClaimedToday(history) && widget.auth.vipClaim.needsVerification) {
        widget.auth.vipClaim.clearVerificationRequired(claimedToday: true);
      }
      setState(() {
        _vip = vip;
        _history = history;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _claimDailyVip() async {
    if (_isClaiming) return;
    setState(() => _isClaiming = true);
    var showVerificationFallback = false;
    try {
      final ok = await widget.auth.vipClaim.claimNow(widget.auth.session);
      if (!mounted) return;
      final message = widget.auth.vipClaim.lastMessage;
      if (ok) {
        Toast.success(message ?? '签到成功，已升级概念版 VIP');
        await _load();
      } else if (widget.auth.vipClaim.needsVerification) {
        showVerificationFallback = true;
      } else {
        Toast.info(message ?? '今日已领取或暂不可领取');
        await _load();
      }
    } catch (e) {
      if (mounted) Toast.error('领取失败：$e');
    } finally {
      if (mounted) setState(() => _isClaiming = false);
    }
    if (showVerificationFallback && mounted) {
      await _showVerificationFallbackDialog();
    }
  }

  Future<void> _refreshAfterVerification() async {
    await _load();
    if (!mounted || _error != null) return;
    await widget.auth.refreshVipInfo();
    if (!mounted) return;
    if (_isClaimedToday(_history)) {
      Toast.success('已同步今日概念版 VIP');
    } else {
      Toast.info('状态已刷新，暂未检测到今日领取记录');
    }
  }

  Future<void> _showVerificationFallbackDialog() async {
    if (!mounted) return;
    final isUpgradeBlocked =
        widget.auth.vipClaim.lastMessage ==
        VipBackgroundTask.upgradeVerificationRequiredMessage;
    final refreshRequested = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        final bodyStyle = Theme.of(dialogContext).textTheme.bodyMedium
            ?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.45);
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.xl),
          ),
          icon: Icon(
            Icons.verified_user_outlined,
            color: colorScheme.error,
            size: 36,
          ),
          title: const Text(
            '需要完成酷狗安全验证',
            style: TextStyle(fontWeight: FontWeight.w800),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isUpgradeBlocked
                      ? '今日畅听 VIP 已领取，但升级概念版触发了酷狗风控验证（错误码 20028），当前应用无法直接弹出滑块验证码。'
                      : '酷狗返回了风控验证拦截（错误码 20028），当前应用无法直接弹出滑块验证码。',
                  style: bodyStyle,
                ),
                const SizedBox(height: 12),
                Text(
                  '1. 请打开官方「酷狗概念版」App，登录同一账号手动完成安全验证，或直接领取今日 VIP（避免在此反复点击加重风控）。\n'
                  '2. 完成后返回本页点击「刷新状态」同步权益；若仅完成验证未领取，可再点「立即签到」。\n'
                  '3. 如需长期减少触发，可在「设置 → API 服务器地址」配置自建服务，避开公共代理共享 IP。',
                  style: bodyStyle,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('知道了'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('我已验证，刷新状态'),
            ),
          ],
        );
      },
    );
    if (refreshRequested == true && mounted) {
      await _refreshAfterVerification();
    }
  }

  /// 今天是否已领取且已升级为概念版 VIP。
  bool _isClaimedToday(VipReceiveHistory? history) {
    if (history == null) return false;
    final today = DateTime.now().toIso8601String().split('T').first;
    for (final item in history.items) {
      if (item.day == today && item.receiveVip == 1 && item.vipType != 'tvip') {
        return true;
      }
    }
    return false;
  }

  bool _needsUpgradeToday(VipReceiveHistory? history) {
    if (history == null) return false;
    final today = DateTime.now().toIso8601String().split('T').first;
    for (final item in history.items) {
      if (item.day == today && item.receiveVip == 1 && item.vipType == 'tvip') {
        return true;
      }
    }
    return false;
  }

  int get _calendarYear {
    final month = _history?.month;
    if (month != null && month.length >= 7) {
      return int.tryParse(month.substring(0, 4)) ?? DateTime.now().year;
    }
    return DateTime.now().year;
  }

  int get _calendarMonth {
    final month = _history?.month;
    if (month != null && month.length >= 7) {
      return int.tryParse(month.substring(5, 7)) ?? DateTime.now().month;
    }
    return DateTime.now().month;
  }

  /// 本月已领取的日期（按日去重）。
  Set<int> get _claimedDays {
    final result = <int>{};
    final prefix =
        '$_calendarYear-${_calendarMonth.toString().padLeft(2, '0')}';
    for (final item in _history?.items ?? const <VipReceiveItem>[]) {
      if (item.receiveVip == 1 && (item.day?.startsWith(prefix) ?? false)) {
        final day = int.tryParse((item.day ?? '').split('-').last);
        if (day != null) result.add(day);
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('会员中心')),
      body: AdaptiveContentPadding(
        child: _isLoading
            ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
            : _error != null
            ? _buildError(context)
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                  children: [
                    const AppPageTitle(
                      title: '我的 VIP',
                      subtitle: '签到、权益与本月领取记录',
                    ),
                    const SizedBox(height: 20),
                    _VipStatusCard(vip: _vip),
                    const SizedBox(height: 16),
                    AnimatedBuilder(
                      animation: widget.auth.vipClaim,
                      builder: (context, _) => _DailyVipCard(
                        isClaiming:
                            _isClaiming || widget.auth.vipClaim.isRunning,
                        claimedToday: _isClaimedToday(_history),
                        needsUpgradeToday: _needsUpgradeToday(_history),
                        needsVerification:
                            widget.auth.vipClaim.needsVerification,
                        autoEnabled: widget.auth.vipClaim.autoEnabled,
                        lastMessage: widget.auth.vipClaim.lastMessage,
                        onAutoChanged: (enabled) =>
                            widget.auth.vipClaim.setAutoEnabled(
                              enabled,
                              session: widget.auth.session,
                            ),
                        onClaim: _claimDailyVip,
                        onRefreshStatus: _refreshAfterVerification,
                        onShowVerificationHelp: _showVerificationFallbackDialog,
                      ),
                    ),
                    if ((_vip?.busiVip.isNotEmpty ?? false)) ...[
                      const SizedBox(height: 24),
                      const _SectionTitle('业务线 VIP'),
                      const SizedBox(height: 8),
                      ..._vip!.busiVip.map((info) => _BusiVipTile(info: info)),
                    ],
                    if ((_history?.items.isNotEmpty ?? false)) ...[
                      const SizedBox(height: 24),
                      const _SectionTitle('本月领取记录'),
                      const SizedBox(height: 4),
                      _VipCalendar(
                        year: _calendarYear,
                        month: _calendarMonth,
                        claimedDays: _claimedDays,
                      ),
                    ],
                  ],
                ),
              ),
      ),
    );
  }

  Widget _buildError(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.cloud_off_rounded,
            size: 56,
            color: colorScheme.onSurfaceVariant.withValues(alpha: .5),
          ),
          const SizedBox(height: 12),
          Text(
            '加载失败：$_error',
            textAlign: TextAlign.center,
            style: TextStyle(color: colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _load,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

/// VIP 状态卡片。
class _VipStatusCard extends StatelessWidget {
  const _VipStatusCard({required this.vip});

  final UserVipInfo? vip;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isVip = vip?.isVipActive ?? false;
    final foreground = isVip
        ? colorScheme.onPrimaryContainer
        : colorScheme.onSurface;
    final secondary = isVip
        ? colorScheme.onPrimaryContainer.withValues(alpha: .72)
        : colorScheme.onSurfaceVariant;
    return AppPanel(
      padding: const EdgeInsets.all(20),
      color: isVip ? colorScheme.primaryContainer : null,
      child: Row(
        children: [
          Icon(
            Icons.workspace_premium_rounded,
            size: 44,
            color: isVip ? colorScheme.primary : colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isVip ? 'VIP 会员已开通' : '暂未开通 VIP',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: foreground,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _statusText(isVip),
                  style: TextStyle(fontSize: 13, color: secondary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _statusText(bool isVip) {
    if (!isVip) return '开通后可享受高品质音乐与更多特权';
    final tags = <String>[];
    if (vip?.hasActiveSuperVip == true) tags.add('豪华 VIP');
    if (vip?.hasActiveConceptVip == true) tags.add('概念版 VIP');
    if (tags.isEmpty) tags.add('畅听 VIP');
    final endTime = vip?.primaryEndTime;
    final endText = endTime != null && endTime.isNotEmpty
        ? '$endTime 到期'
        : null;
    return [tags.join(' · '), ?endText].join(' · ');
  }
}

/// 每日 VIP 领取卡片（含自动签到开关）。
class _DailyVipCard extends StatelessWidget {
  const _DailyVipCard({
    required this.isClaiming,
    required this.claimedToday,
    required this.needsUpgradeToday,
    required this.needsVerification,
    required this.autoEnabled,
    this.lastMessage,
    required this.onAutoChanged,
    required this.onClaim,
    required this.onRefreshStatus,
    required this.onShowVerificationHelp,
  });

  final bool isClaiming;
  final bool claimedToday;
  final bool needsUpgradeToday;
  final bool needsVerification;
  final bool autoEnabled;
  final String? lastMessage;
  final ValueChanged<bool> onAutoChanged;
  final VoidCallback onClaim;
  final VoidCallback onRefreshStatus;
  final VoidCallback onShowVerificationHelp;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final showVerificationBanner = !claimedToday && needsVerification;
    return AppPanel(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Row(
            children: [
              Icon(
                Icons.card_giftcard_rounded,
                color: colorScheme.primary,
                size: 32,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '每日 VIP 福利',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      claimedToday
                          ? '今日概念版 VIP 福利已领取，明天再来吧'
                          : showVerificationBanner
                          ? (lastMessage ?? '触发酷狗安全验证（20028），请先手动处理后再试')
                          : needsUpgradeToday
                          ? '已领畅听 VIP，点击继续升级概念版 VIP'
                          : (lastMessage ?? '每天签到可自动领取并升级为概念版 VIP'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: showVerificationBanner
                            ? colorScheme.error
                            : colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              FilledButton(
                onPressed: isClaiming || claimedToday ? null : onClaim,
                child: isClaiming
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2.2),
                      )
                    : Text(
                        claimedToday
                            ? '今日已领取'
                            : needsUpgradeToday
                            ? '升级概念版'
                            : '立即签到',
                      ),
              ),
            ],
          ),
          if (showVerificationBanner) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: colorScheme.errorContainer.withValues(alpha: .35),
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(
                  color: colorScheme.error.withValues(alpha: .28),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.verified_user_outlined,
                        size: 18,
                        color: colorScheme.error,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '需要到官方酷狗概念版手动验证',
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: colorScheme.error,
                              ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '当前应用无法直接弹出酷狗滑块验证码。请先到官方「酷狗概念版」完成验证或领取今日 VIP，再回来刷新状态；也可在设置中配置自建 API 地址。',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: isClaiming ? null : onRefreshStatus,
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: const Text('刷新状态'),
                      ),
                      TextButton(
                        onPressed: onShowVerificationHelp,
                        child: const Text('处理说明'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const Divider(height: 24),
          Row(
            children: [
              Icon(
                Icons.autorenew_rounded,
                color: colorScheme.primary,
                size: 22,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '自动签到领取概念版 VIP',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      '每日打开应用自动签到并升级为概念版 VIP',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(value: autoEnabled, onChanged: onAutoChanged),
            ],
          ),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return AppSectionHeader(title: title);
  }
}

/// 业务线 VIP 信息行。
class _BusiVipTile extends StatelessWidget {
  const _BusiVipTile({required this.info});

  final BusiVipInfo info;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AppPanel(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      borderRadius: AppRadius.md,
      child: Row(
        children: [
          Icon(
            info.isVip ? Icons.verified_rounded : Icons.verified_outlined,
            color: info.isVip
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
            size: 22,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  info.busiType ?? '未知业务',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                if (info.productType case final product?)
                  Text(
                    '产品：$product',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                if (info.vipEndTime case final endTime? when endTime.isNotEmpty)
                  Text(
                    '到期：$endTime',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          Text(
            info.isVip ? '已开通' : '未开通',
            style: TextStyle(
              fontSize: 13,
              color: info.isVip
                  ? colorScheme.primary
                  : colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

/// 本月领取记录日历，已领取日期高亮。
class _VipCalendar extends StatelessWidget {
  const _VipCalendar({
    required this.year,
    required this.month,
    required this.claimedDays,
  });

  final int year;
  final int month;
  final Set<int> claimedDays;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final firstWeekday = DateTime(year, month, 1).weekday;
    final daysInMonth = DateTime(year, month + 1, 0).day;
    final leading = List<int>.filled(firstWeekday - 1, 0);
    final cells = <int>[
      ...leading,
      ...List.generate(daysInMonth, (i) => i + 1),
    ];
    return AppPanel(
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '$year 年 $month 月',
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 10),
          GridView.count(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            crossAxisCount: 7,
            mainAxisSpacing: 4,
            children: [
              for (final label in const ['一', '二', '三', '四', '五', '六', '日'])
                Center(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              for (final day in cells)
                day == 0
                    ? const SizedBox.shrink()
                    : _CalendarDay(
                        day: day,
                        claimed: claimedDays.contains(day),
                      ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CalendarDay extends StatelessWidget {
  const _CalendarDay({required this.day, required this.claimed});

  final int day;
  final bool claimed;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        width: 34,
        height: 34,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: claimed ? colorScheme.primary : null,
          shape: BoxShape.circle,
        ),
        child: Text(
          '$day',
          style: TextStyle(
            color: claimed ? colorScheme.onPrimary : colorScheme.onSurface,
            fontWeight: claimed ? FontWeight.w800 : FontWeight.w500,
            fontSize: 14,
          ),
        ),
      ),
    );
  }
}
