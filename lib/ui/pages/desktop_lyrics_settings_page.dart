import 'package:flutter/material.dart';
import '../design_tokens.dart';
import '../widgets/app_section.dart';
import '../widgets/state_selector.dart';

import '../../controllers/player_controller.dart';
import '../../services/desktop_lyrics_service.dart';

class DesktopLyricsSettingsPage extends StatefulWidget {
  const DesktopLyricsSettingsPage({super.key, required this.player});

  final PlayerController player;

  @override
  State<DesktopLyricsSettingsPage> createState() =>
      _DesktopLyricsSettingsPageState();
}

class _DesktopLyricsSettingsPageState extends State<DesktopLyricsSettingsPage> {
  late DesktopLyricsSettings _settings;

  @override
  void initState() {
    super.initState();
    _settings = widget.player.desktopLyricsSettings;
    widget.player.addListener(_onPlayerChanged);
    if (widget.player.isDesktopLyricsStyleSupported) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.player.setDesktopLyricsPreviewVisible(true);
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant DesktopLyricsSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_onPlayerChanged);
      widget.player.addListener(_onPlayerChanged);
      _settings = widget.player.desktopLyricsSettings;
    }
  }

  void _onPlayerChanged() {
    if (!mounted) return;
    final latest = widget.player.desktopLyricsSettings;
    if (latest.opacity != _settings.opacity ||
        latest.locked != _settings.locked ||
        latest.passthrough != _settings.passthrough ||
        latest.textColor != _settings.textColor ||
        latest.backgroundColor != _settings.backgroundColor ||
        latest.fontSize != _settings.fontSize) {
      setState(() => _settings = latest);
    }
  }

  @override
  void dispose() {
    widget.player.removeListener(_onPlayerChanged);
    if (widget.player.isDesktopLyricsStyleSupported) {
      widget.player.setDesktopLyricsPreviewVisible(false);
    }
    super.dispose();
  }

  void _update(DesktopLyricsSettings Function(DesktopLyricsSettings s) fn) {
    setState(() => _settings = fn(_settings));
    widget.player.updateDesktopLyricsSettings(_settings);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (!widget.player.isDesktopLyricsStyleSupported) {
      return Scaffold(
        appBar: AppBar(
          title: const Text('状态栏歌词设置'),
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
          children: [
            const _SectionHeader(title: '系统状态栏'),
            const SizedBox(height: 8),
            _SettingsCard(
              children: [
                ListenableSelector<bool>(
                  listenable: widget.player,
                  selector: () => widget.player.desktopLyricsEnabled,
                  builder: (context, enabled, _) {
                    return _SwitchTile(
                      icon: Icons.lyrics_rounded,
                      iconColor: colorScheme.primary,
                      title: '状态栏歌词',
                      subtitle:
                          'macOS 状态栏歌词自动遵循系统顶部菜单栏外观与深浅模式，不支持悬浮窗透明度、颜色或锁定位置。',
                      value: enabled,
                      onChanged: (v) =>
                          widget.player.setDesktopLyricsEnabled(v),
                    );
                  },
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('桌面歌词设置'),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
        children: [
          // Background opacity
          _SectionHeader(title: '外观'),
          const SizedBox(height: 8),
          _SettingsCard(
            children: [
              _SliderTile(
                icon: Icons.opacity_rounded,
                iconColor: colorScheme.primary,
                title: '背景透明度',
                value: _settings.opacity,
                min: 0.0,
                max: 1.0,
                label: '${(_settings.opacity * 100).round()}%',
                onChanged: (v) => _update((s) => s.copyWith(opacity: v)),
              ),
              _SettingsDivider(),
              _SliderTile(
                icon: Icons.format_size_rounded,
                iconColor: colorScheme.primary,
                title: '字体大小',
                value: _settings.fontSize,
                min: 12,
                max: 48,
                label: '${_settings.fontSize.round()}sp',
                onChanged: (v) => _update((s) => s.copyWith(fontSize: v)),
              ),
              _SettingsDivider(),
              _ColorPickerTile(
                title: '歌词颜色',
                currentColor: Color(_settings.textColor),
                presets: const [
                  Colors.white,
                  Color(0xFFFFD700), // Gold
                  Color(0xFFFF69B4), // Pink
                  Color(0xFF00BFFF), // Sky blue
                  Color(0xFF00FF7F), // Spring green
                  Color(0xFFFF6347), // Tomato
                  Color(0xFF000000), // Black
                ],
                onChanged: (c) =>
                    _update((s) => s.copyWith(textColor: c.toARGB32())),
              ),
              _SettingsDivider(),
              _ColorPickerTile(
                title: '背景颜色',
                currentColor: Color(_settings.backgroundColor),
                presets: const [
                  Color(0xFF1A1A2E), // Default Dark Blue
                  Color(0xFF000000), // Black
                  Color(0xFF222222), // Dark Grey
                  Color(0xFF3B1E1E), // Dark Red/Brown
                  Color(0xFF1B3B1E), // Dark Green
                  Color(0xFF2A1E3B), // Dark Purple
                  Color(0xFF1E353B), // Dark Teal
                ],
                onChanged: (c) =>
                    _update((s) => s.copyWith(backgroundColor: c.toARGB32())),
              ),
            ],
          ),
          const SizedBox(height: 24),
          // Behavior
          _SectionHeader(title: '行为'),
          const SizedBox(height: 8),
          _SettingsCard(
            children: [
              _SwitchTile(
                icon: Icons.lock_rounded,
                iconColor: colorScheme.primary,
                title: '锁定位置',
                subtitle: _settings.locked
                    ? '在此关闭即可解锁。已允许通知时也可点「解锁悬浮窗」'
                    : '锁定后无法拖动歌词悬浮窗',
                value: _settings.locked,
                onChanged: (v) =>
                    _update((s) => s.copyWith(locked: v, passthrough: v)),
              ),
              _SettingsDivider(),
              _SwitchTile(
                icon: Icons.touch_app_rounded,
                iconColor: colorScheme.primary,
                title: '触摸穿透',
                subtitle: _settings.locked ? '锁定位置时自动开启' : '启用后点击事件会穿透到下层应用',
                value: _settings.locked ? true : _settings.passthrough,
                onChanged: _settings.locked
                    ? null // Disabled when locked (auto-enabled)
                    : (v) => _update((s) => s.copyWith(passthrough: v)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// --- Shared widgets ---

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

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.children});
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

class _SettingsDivider extends StatelessWidget {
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

class _SliderTile extends StatelessWidget {
  const _SliderTile({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.label,
    required this.onChanged,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final double value;
  final double min;
  final double max;
  final String label;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _SettingsIcon(icon: icon, color: iconColor),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(
                    context,
                  ).textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: colorScheme.primary.withValues(alpha: .10),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: colorScheme.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
            ),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }
}

class _SwitchTile extends StatelessWidget {
  const _SwitchTile({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 41),
        child: Row(
          children: [
            _SettingsIcon(icon: icon, color: iconColor),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Switch(value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

class _SettingsIcon extends StatelessWidget {
  const _SettingsIcon({required this.icon, required this.color});

  final IconData icon;
  final Color color;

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
      child: Icon(icon, size: 19, color: color),
    );
  }
}

class _ColorPickerTile extends StatelessWidget {
  const _ColorPickerTile({
    required this.title,
    required this.currentColor,
    required this.presets,
    required this.onChanged,
  });

  final String title;
  final Color currentColor;
  final List<Color> presets;
  final ValueChanged<Color> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _SettingsIcon(
                icon: Icons.palette_rounded,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 12),
              Text(
                title,
                style: Theme.of(
                  context,
                ).textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final color in presets)
                GestureDetector(
                  onTap: () => onChanged(color),
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: currentColor.toARGB32() == color.toARGB32()
                            ? Theme.of(context).colorScheme.primary
                            : (color.toARGB32() == Colors.black.toARGB32()
                                  ? Colors.white30
                                  : Colors.transparent),
                        width: 2.5,
                      ),
                    ),
                    child: currentColor.toARGB32() == color.toARGB32()
                        ? Icon(
                            Icons.check_rounded,
                            color: color.toARGB32() == Colors.black.toARGB32()
                                ? Colors.white70
                                : Colors.black54,
                            size: 20,
                          )
                        : null,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
