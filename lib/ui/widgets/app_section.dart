import 'package:flutter/material.dart';

import '../design_tokens.dart';

/// 统一的分区标题（标题 + 可选尾部操作）。
class AppSectionHeader extends StatelessWidget {
  const AppSectionHeader({
    super.key,
    required this.title,
    this.action,
    this.subtitle,
  });

  final String title;
  final Widget? action;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                  color: colorScheme.onSurface,
                  letterSpacing: 0,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 4),
                Text(
                  subtitle!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (action != null) ...[const SizedBox(width: 12), action!],
      ],
    );
  }
}

/// 页面级标题：大标题只用于页面首屏，不与 AppBar 重复。
class AppPageTitle extends StatelessWidget {
  const AppPageTitle({
    super.key,
    required this.title,
    this.eyebrow,
    this.subtitle,
    this.trailing,
  });

  final String title;
  final String? eyebrow;
  final String? subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (eyebrow != null) ...[
                Text(
                  eyebrow!.toUpperCase(),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.primary,
                    fontWeight: FontWeight.w700,
                    letterSpacing: .04,
                  ),
                ),
                const SizedBox(height: 7),
              ],
              Text(
                title,
                style: theme.textTheme.displaySmall?.copyWith(
                  color: colorScheme.onSurface,
                  letterSpacing: 0,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 7),
                Text(
                  subtitle!,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (trailing != null) ...[const SizedBox(width: 16), trailing!],
      ],
    );
  }
}

/// BitChord 风中性面板：细描边、低阴影，避免卡片套卡片。
class AppPanel extends StatelessWidget {
  const AppPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AppSpacing.lg),
    this.margin,
    this.onTap,
    this.color,
    this.borderColor,
    this.borderRadius = AppRadius.lg,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final VoidCallback? onTap;
  final Color? color;
  final Color? borderColor;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(borderRadius);
    final body = Padding(padding: padding, child: child);
    final decorated = DecoratedBox(
      decoration: BoxDecoration(
        color: color ?? colorScheme.surface,
        borderRadius: radius,
        border: Border.all(color: borderColor ?? colorScheme.outlineVariant),
      ),
      child: body,
    );

    return Container(
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: AppShadow.card,
      ),
      child: onTap == null
          ? decorated
          : Material(
              color: Colors.transparent,
              child: Ink(
                decoration: BoxDecoration(
                  color: color ?? colorScheme.surface,
                  borderRadius: radius,
                  border: Border.all(
                    color: borderColor ?? colorScheme.outlineVariant,
                  ),
                ),
                child: InkWell(borderRadius: radius, onTap: onTap, child: body),
              ),
            ),
    );
  }
}

/// 黑白胶囊分段控件，替代视觉过重的 ChoiceChip / TabBar 组合。
class AppSegmentedControl<T> extends StatelessWidget {
  const AppSegmentedControl({
    super.key,
    required this.values,
    required this.selected,
    required this.labelBuilder,
    required this.onSelected,
    this.expanded = true,
    this.positionAnimation,
  });

  final List<T> values;
  final T selected;
  final String Function(T value) labelBuilder;
  final ValueChanged<T> onSelected;
  final bool expanded;
  final Animation<double>? positionAnimation;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: positionAnimation != null && values.length >= 2 && expanded
          ? AnimatedBuilder(
              animation: positionAnimation!,
              builder: (context, _) {
                final maxIndex = values.length - 1;
                final t = positionAnimation!.value
                    .clamp(0.0, maxIndex.toDouble())
                    .toDouble();
                return Stack(
                  children: [
                    Positioned.fill(
                      child: Align(
                        alignment: Alignment(-1.0 + 2.0 * t / maxIndex, 0),
                        child: FractionallySizedBox(
                          widthFactor: 1 / values.length,
                          heightFactor: 1,
                          child: DecoratedBox(
                            key: const ValueKey<String>(
                              'app-segmented-control-selection',
                            ),
                            decoration: BoxDecoration(
                              color: colorScheme.surface,
                              borderRadius: BorderRadius.circular(
                                AppRadius.pill,
                              ),
                              boxShadow: AppShadow.card,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.max,
                      children: [
                        for (var i = 0; i < values.length; i++)
                          Expanded(
                            child: _segment(
                              context,
                              values[i],
                              textColor: Color.lerp(
                                colorScheme.onSurfaceVariant,
                                colorScheme.onSurface,
                                (1.0 - (t - i).abs())
                                    .clamp(0.0, 1.0)
                                    .toDouble(),
                              ),
                              fontWeight: (1.0 - (t - i).abs()) >= .5
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              useAnimatedDecoration: false,
                              keySelected: false,
                            ),
                          ),
                      ],
                    ),
                  ],
                );
              },
            )
          : Row(
              mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
              children: [
                for (final value in values)
                  expanded
                      ? Expanded(child: _segment(context, value))
                      : _segment(context, value),
              ],
            ),
    );
  }

  Widget _segment(
    BuildContext context,
    T value, {
    Color? textColor,
    FontWeight? fontWeight,
    bool useAnimatedDecoration = true,
    bool keySelected = true,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final isSelected = value == selected;
    final segment = useAnimatedDecoration
        ? AnimatedContainer(
            key: keySelected && isSelected
                ? const ValueKey<String>('app-segmented-control-selection')
                : null,
            duration: AppMotion.fast,
            curve: AppMotion.ease,
            constraints: const BoxConstraints(minHeight: 34),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              color: isSelected ? colorScheme.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(AppRadius.pill),
              boxShadow: isSelected ? AppShadow.card : null,
            ),
            alignment: Alignment.center,
            child: _label(
              context,
              value,
              textColor:
                  textColor ??
                  (isSelected
                      ? colorScheme.onSurface
                      : colorScheme.onSurfaceVariant),
              fontWeight:
                  fontWeight ??
                  (isSelected ? FontWeight.w700 : FontWeight.w500),
            ),
          )
        : Container(
            constraints: const BoxConstraints(minHeight: 34),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            alignment: Alignment.center,
            child: _label(
              context,
              value,
              textColor:
                  textColor ??
                  (isSelected
                      ? colorScheme.onSurface
                      : colorScheme.onSurfaceVariant),
              fontWeight:
                  fontWeight ??
                  (isSelected ? FontWeight.w700 : FontWeight.w500),
            ),
          );
    return Semantics(
      selected: isSelected,
      button: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => onSelected(value),
          borderRadius: BorderRadius.circular(AppRadius.pill),
          child: segment,
        ),
      ),
    );
  }

  Widget _label(
    BuildContext context,
    T value, {
    required Color textColor,
    required FontWeight fontWeight,
  }) {
    return Text(
      labelBuilder(value),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
        color: textColor,
        fontWeight: fontWeight,
      ),
    );
  }
}

/// 通用横向卡片列表（标题 + 横向滚动）。
class AppHorizontalRail<T> extends StatelessWidget {
  const AppHorizontalRail({
    super.key,
    required this.title,
    required this.items,
    required this.height,
    required this.itemBuilder,
    this.itemWidth,
    this.padding = const EdgeInsets.symmetric(horizontal: 18),
    this.separatorWidth = 12,
    this.action,
    this.topPadding = 20,
    this.headerPadding,
  });

  final String title;
  final List<T> items;
  final double height;
  final double? itemWidth;
  final Widget Function(BuildContext context, T item) itemBuilder;
  final EdgeInsetsGeometry padding;
  final double separatorWidth;
  final Widget? action;
  final double topPadding;
  final EdgeInsetsGeometry? headerPadding;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.only(top: topPadding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: headerPadding ?? padding,
            child: AppSectionHeader(title: title, action: action),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: height,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: padding,
              itemCount: items.length,
              separatorBuilder: (_, _) => SizedBox(width: separatorWidth),
              itemBuilder: (context, index) {
                final item = items[index];
                final child = itemBuilder(context, item);
                final sized = itemWidth == null
                    ? child
                    : SizedBox(width: itemWidth, child: child);
                // 桌面端显示手型光标，增强可点击感知。
                return MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: sized,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
