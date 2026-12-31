import 'package:flutter/material.dart';

import '../../controllers/player_controller.dart';
import '../../services/status_bar_lyrics_service.dart';

class StatusBarLyricsSettingsPage extends StatefulWidget {
  const StatusBarLyricsSettingsPage({super.key, required this.player});

  final PlayerController player;

  @override
  State<StatusBarLyricsSettingsPage> createState() =>
      _StatusBarLyricsSettingsPageState();
}

class _StatusBarLyricsSettingsPageState
    extends State<StatusBarLyricsSettingsPage> {
  late StatusBarLyricsSettings _settings;

  @override
  void initState() {
    super.initState();
    _settings = widget.player.statusBarOverlayLyricsSettings;
    widget.player.addListener(_changed);
  }

  void _changed() {
    if (mounted) {
      setState(() => _settings = widget.player.statusBarOverlayLyricsSettings);
    }
  }

  @override
  void dispose() {
    widget.player.removeListener(_changed);
    super.dispose();
  }

  void _update(StatusBarLyricsSettings Function(StatusBarLyricsSettings) fn) {
    final next = fn(_settings);
    setState(() => _settings = next);
    widget.player.updateStatusBarOverlayLyricsSettings(next);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('状态栏歌词设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SwitchListTile.adaptive(
            title: const Text('状态栏歌词'),
            subtitle: const Text('单行透明文字，和系统时间、电量位于同一顶部区域'),
            value: widget.player.statusBarOverlayLyricsEnabled,
            onChanged: (value) =>
                widget.player.setStatusBarOverlayLyricsEnabled(value),
          ),
          const Divider(),
          _slider(
            title: '字体大小',
            value: _settings.fontSize,
            min: 8,
            max: 32,
            label: '${_settings.fontSize.round()}sp',
            onChanged: (value) => _update((s) => s.copyWith(fontSize: value)),
          ),
          _slider(
            title: '显示宽度',
            value: _settings.width,
            min: 160,
            max: 600,
            label: '${_settings.width.round()}dp',
            onChanged: (value) => _update((s) => s.copyWith(width: value)),
          ),
          _slider(
            title: '左右偏移',
            value: _settings.offsetX,
            min: -400,
            max: 400,
            label: '${_settings.offsetX.round()}dp',
            onChanged: (value) => _update((s) => s.copyWith(offsetX: value)),
          ),
          _slider(
            title: '上下偏移',
            value: _settings.offsetY,
            min: -80,
            max: 160,
            label: '${_settings.offsetY.round()}dp',
            onChanged: (value) => _update((s) => s.copyWith(offsetY: value)),
          ),
          const SizedBox(height: 12),
          _ColorTile(
            title: '已唱歌词颜色',
            color: Color(_settings.playedColor),
            onChanged: (color) =>
                _update((s) => s.copyWith(playedColor: color.toARGB32())),
          ),
          _ColorTile(
            title: '未唱歌词颜色',
            color: Color(_settings.unplayedColor),
            onChanged: (color) =>
                _update((s) => s.copyWith(unplayedColor: color.toARGB32())),
          ),
        ],
      ),
    );
  }

  Widget _slider({
    required String title,
    required double value,
    required double min,
    required double max,
    required String label,
    required ValueChanged<double> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(title)),
            Text(label),
          ],
        ),
        Slider(
          value: value.clamp(min, max),
          min: min,
          max: max,
          onChanged: onChanged,
        ),
      ],
    );
  }
}

class _ColorTile extends StatelessWidget {
  const _ColorTile({
    required this.title,
    required this.color,
    required this.onChanged,
  });

  final String title;
  final Color color;
  final ValueChanged<Color> onChanged;

  @override
  Widget build(BuildContext context) {
    const colors = [
      Colors.white,
      Color(0xFF00E5FF),
      Color(0xFFFFD740),
      Color(0xFFFF4081),
      Colors.greenAccent,
      Colors.white54,
    ];
    return ListTile(
      title: Text(title),
      trailing: Wrap(
        spacing: 8,
        children: [
          for (final preset in colors)
            GestureDetector(
              onTap: () => onChanged(preset),
              child: CircleAvatar(
                radius: 14,
                backgroundColor: preset,
                child: color.toARGB32() == preset.toARGB32()
                    ? const Icon(Icons.check, size: 16, color: Colors.black)
                    : null,
              ),
            ),
        ],
      ),
    );
  }
}
