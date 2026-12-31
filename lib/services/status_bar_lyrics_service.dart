import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class StatusBarLyricsSettings {
  const StatusBarLyricsSettings({
    this.fontSize = 16,
    this.playedColor = 0xFFFFFFFF,
    this.unplayedColor = 0x99FFFFFF,
    this.width = 320,
    this.offsetX = 0,
    this.offsetY = 0,
  });

  final double fontSize;
  final int playedColor;
  final int unplayedColor;
  final double width;
  final double offsetX;
  final double offsetY;

  StatusBarLyricsSettings copyWith({
    double? fontSize,
    int? playedColor,
    int? unplayedColor,
    double? width,
    double? offsetX,
    double? offsetY,
  }) {
    return StatusBarLyricsSettings(
      fontSize: fontSize ?? this.fontSize,
      playedColor: playedColor ?? this.playedColor,
      unplayedColor: unplayedColor ?? this.unplayedColor,
      width: width ?? this.width,
      offsetX: offsetX ?? this.offsetX,
      offsetY: offsetY ?? this.offsetY,
    );
  }

  Map<String, dynamic> toMap() => {
    'fontSize': fontSize,
    'playedColor': playedColor,
    'unplayedColor': unplayedColor,
    'width': width,
    'offsetX': offsetX,
    'offsetY': offsetY,
  };

  factory StatusBarLyricsSettings.fromMap(Map<String, dynamic> map) {
    return StatusBarLyricsSettings(
      fontSize: (map['fontSize'] as num?)?.toDouble() ?? 16,
      playedColor: (map['playedColor'] as num?)?.toInt() ?? 0xFFFFFFFF,
      unplayedColor: (map['unplayedColor'] as num?)?.toInt() ?? 0x99FFFFFF,
      width: (map['width'] as num?)?.toDouble() ?? 320,
      offsetX: (map['offsetX'] as num?)?.toDouble() ?? 0,
      offsetY: (map['offsetY'] as num?)?.toDouble() ?? 0,
    );
  }
}

class StatusBarLyricsService {
  static const _channel = MethodChannel('kgka_music_hl/status_bar_lyrics');

  static bool get isSupportedPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<bool> checkPermission() async {
    if (!isSupportedPlatform) return false;
    try {
      return await _channel.invokeMethod<bool>('checkPermission') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> requestPermission() async {
    if (!isSupportedPlatform) return;
    try {
      await _channel.invokeMethod<void>('requestPermission');
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  Future<bool> show({
    required String current,
    required StatusBarLyricsSettings settings,
    double progress = 0,
  }) async {
    if (!isSupportedPlatform) return false;
    try {
      await _channel.invokeMethod<void>('show', {
        'current': current,
        'progress': progress,
        ...settings.toMap(),
      });
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> update({
    required String current,
    required StatusBarLyricsSettings settings,
    double progress = 0,
  }) async {
    if (!isSupportedPlatform) return;
    try {
      await _channel.invokeMethod<void>('update', {
        'current': current,
        'progress': progress,
        ...settings.toMap(),
      });
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  Future<void> updateProgress(double progress) async {
    if (!isSupportedPlatform) return;
    try {
      await _channel.invokeMethod<void>('updateProgress', {
        'progress': progress,
      });
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  Future<void> hide() async {
    if (!isSupportedPlatform) return;
    try {
      await _channel.invokeMethod<void>('hide');
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }
}
