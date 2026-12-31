import 'package:flutter/material.dart';

import '../design_tokens.dart';
import 'app_section.dart';

/// 设置页分区标题。
class SettingsSectionHeader extends StatelessWidget {
  const SettingsSectionHeader({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: AppSectionHeader(title: title),
    );
  }
}

/// 设置页卡片容器。
class SettingsCard extends StatelessWidget {
  const SettingsCard({super.key, required this.children});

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

/// 设置页普通条目。
class SettingsTile extends StatelessWidget {
  const SettingsTile({
    super.key,
    required this.icon,
    required this.title,
    this.iconColor,
    this.titleColor,
    this.subtitle,
    this.loading = false,
    this.onTap,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final Color? titleColor;
  final String? subtitle;
  final bool loading;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final effectiveIconColor = iconColor ?? colorScheme.primary;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 59),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            child: Row(
              children: [
                SettingsIcon(
                  icon: icon,
                  color: effectiveIconColor,
                  loading: loading,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: titleColor,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 3),
                        Text(
                          subtitle!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                height: 1.35,
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (onTap != null) ...[
                  const SizedBox(width: 8),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: colorScheme.outline,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 设置页开关条目。
///
/// [enabled] 为 false 时整条置灰且不响应点击。用于「子项依赖总开关」的场景：
/// 与其把子项藏起来（用户不知道有这功能），不如留在原位置灰（用户知道
/// 它存在、也知道要先开总开关）。
class SettingsSwitchTile extends StatelessWidget {
  const SettingsSwitchTile({
    super.key,
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
    this.iconColor,
    this.subtitle,
    this.enabled = true,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final dimmed = !enabled;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 59),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        child: Row(
          children: [
            SettingsIcon(
              icon: icon,
              color: dimmed
                  ? colorScheme.onSurfaceVariant.withValues(alpha: .55)
                  : (iconColor ?? colorScheme.primary),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: dimmed
                          ? colorScheme.onSurfaceVariant.withValues(alpha: .7)
                          : null,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant.withValues(
                          alpha: dimmed ? .5 : 1,
                        ),
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Switch(
              value: value,
              onChanged: dimmed ? null : onChanged,
            ),
          ],
        ),
      ),
    );
  }
}

/// 设置页滑块条目（数值型设置）。
///
/// 拖动时只在本地更新显示，松手（[onChangeEnd]）才写盘——避免每移动一个
/// 像素就触发一次 SharedPreferences 写入与全局重建。
class SettingsSliderTile extends StatefulWidget {
  const SettingsSliderTile({
    super.key,
    required this.icon,
    required this.title,
    required this.value,
    required this.max,
    required this.onChanged,
    this.subtitle,
    this.iconColor,
    this.min = 0,
    this.step = 1,
    this.unit = '',
    this.valueLabel,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final String? subtitle;
  final double value;
  final double min;
  final double max;

  /// 每个刻度代表的数值跨度。滑条刻度数由 `(max - min) / step` 推出。
  final double step;
  final String unit;

  /// 自定义当前值的显示文案；为空时显示 `数值 + unit`。
  final String Function(double value)? valueLabel;
  final ValueChanged<double> onChanged;

  @override
  State<SettingsSliderTile> createState() => _SettingsSliderTileState();
}

class _SettingsSliderTileState extends State<SettingsSliderTile> {
  late double _current;

  @override
  void initState() {
    super.initState();
    _current = widget.value.clamp(widget.min, widget.max);
  }

  @override
  void didUpdateWidget(covariant SettingsSliderTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部值变化（例如别处改了设置）时同步显示；拖动过程中不会触发，
    // 因为拖动期间父组件不会把新值写回来。
    if (widget.value != oldWidget.value ||
        widget.min != oldWidget.min ||
        widget.max != oldWidget.max) {
      _current = widget.value.clamp(widget.min, widget.max);
    }
  }

  int get _divisions {
    final span = widget.max - widget.min;
    if (widget.step <= 0 || span <= 0) return 1;
    return (span / widget.step).round().clamp(1, 1000);
  }

  String get _label {
    final custom = widget.valueLabel;
    if (custom != null) return custom(_current);
    final rounded = _current.round();
    return '$rounded${widget.unit}';
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingsIcon(
            icon: widget.icon,
            color: widget.iconColor ?? colorScheme.primary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _label,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
                if (widget.subtitle != null) ...[
                  const SizedBox(height: 3),
                  Text(
                    widget.subtitle!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ],
                Slider(
                  value: _current,
                  min: widget.min,
                  max: widget.max,
                  divisions: _divisions,
                  label: _label,
                  onChanged: (v) => setState(() => _current = v),
                  onChangeEnd: widget.onChanged,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}


/// 设置条目前的圆角图标底座。
class SettingsIcon extends StatelessWidget {
  const SettingsIcon({
    super.key,
    required this.icon,
    required this.color,
    this.loading = false,
  });

  final IconData icon;
  final Color color;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: color.withValues(alpha: .10),
        borderRadius: BorderRadius.circular(11),
      ),
      alignment: Alignment.center,
      child: loading
          ? SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2.1, color: color),
            )
          : Icon(icon, size: 19, color: color),
    );
  }
}

/// 设置条目分隔线。
class SettingsDivider extends StatelessWidget {
  const SettingsDivider({super.key});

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
