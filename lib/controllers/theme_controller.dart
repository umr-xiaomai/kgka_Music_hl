import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/device_info_service.dart';
import '../ui/adaptive_layout.dart';

/// 全局个性化设置控制器。
///
/// 管理：
/// - 全局种子色（影响配色方案）
/// - 自定义全局背景图（开关 + 图片路径 + 透明度）
/// - 播放器背景模糊半径（只影响播放页封面背景）
/// - 切歌时背景与封面的交叉淡化过渡
///
/// 通过 SharedPreferences 持久化，通过 ChangeNotifier 驱动 UI 重建。
class ThemeController extends ChangeNotifier {
  ThemeController() {
    _instance = this;
  }

  static ThemeController? _instance;
  static ThemeController get instance => _instance!;
  static ThemeController? get maybeInstance => _instance;

  // ===== SharedPreferences keys =====
  static const _seedColorKey = 'theme.seed_color';
  static const _bgEnabledKey = 'theme.bg_enabled';
  static const _bgImagePathKey = 'theme.bg_image_path';
  static const _bgOpacityKey = 'theme.bg_opacity';
  static const _playerBgBlurKey = 'theme.player_bg_blur';
  static const _coverCrossfadeEnabledKey = 'theme.cover_crossfade_enabled';
  static const _landscapeEnabledKey = 'theme.landscape_enabled';
  static const _carModeEnabledKey = 'theme.car_mode_enabled';
  static const _fontScaleKey = 'theme.font_scale';
  static const _themeModeKey = 'theme.mode';
  static const _liquidGlassEnabledKey = 'theme.liquid_glass_enabled';
  static const _carModeScaleKey = 'theme.car_mode_scale';

  /// 车机模式界面缩放档位。
  static const carModeScaleOptions = [0.85, 1.0, 1.15, 1.3, 1.5];

  /// 全局字体大小档位（1.0 = 标准，1.1 = 大，1.2 = 特大）。
  static const fontScaleOptions = [1.0, 1.1, 1.2];

  /// 播放器背景模糊半径上限（px）。
  static const double maxPlayerBackgroundBlur = 80.0;

  /// 播放器背景模糊半径的刻度间隔（px）。
  ///
  /// 滑条每个可选值是 0、5、10 … 80。用离散刻度而不是连续值，是因为
  /// 模糊半径再细分肉眼也分辨不出，反而让「调到哪一档」变得难以复现。
  static const double playerBackgroundBlurStep = 5.0;

  /// 播放器背景模糊半径默认值（px）。
  static const double defaultPlayerBackgroundBlur = 30.0;

  /// 车机模式下文字放大倍数（远距离观看更清晰）。
  static const double carModeFontScaleFactor = 1.12;

  /// 预设种子色列表。
  static const presetColors = <_PresetColor>[
    _PresetColor(name: '经典蓝', color: Color(0xFF1478FF)),
    _PresetColor(name: '酷狗红', color: Color(0xFFFF2D55)),
    _PresetColor(name: '清新绿', color: Color(0xFF24C768)),
    _PresetColor(name: '优雅紫', color: Color(0xFF8B5CF6)),
    _PresetColor(name: '暖阳橙', color: Color(0xFFF59E0B)),
    _PresetColor(name: '樱花粉', color: Color(0xFFEC4899)),
    _PresetColor(name: '天际青', color: Color(0xFF06B6D4)),
    _PresetColor(name: '石墨灰', color: Color(0xFF64748B)),
  ];

  Color _seedColor = const Color(0xFF1478FF);
  ThemeMode _themeMode = ThemeMode.system;
  bool _backgroundEnabled = false;
  String? _backgroundImagePath;
  double _backgroundOpacity = 0.15;
  double _playerBackgroundBlur = defaultPlayerBackgroundBlur;
  bool _coverCrossfadeEnabled = true;
  bool _landscapeEnabled = false;
  bool _carModeEnabled = false;
  double _fontScale = 1.0;
  bool _liquidGlassEnabled = true;
  double _carModeScale = 1.15;
  // 车机检测结果缓存（设备不变，启动时检测一次）。
  bool _isAutomotiveDevice = false;

  bool? _lastAppliedIsTablet;
  bool? _lastAppliedLandscapeEnabled;
  bool? _lastAppliedCarModeEnabled;

  Color get seedColor => _seedColor;
  ThemeMode get themeMode => _themeMode;
  String get themeModeLabel => switch (_themeMode) {
    ThemeMode.system => '跟随系统',
    ThemeMode.light => '浅色模式',
    ThemeMode.dark => '深色模式',
  };
  bool get backgroundEnabled => _backgroundEnabled;
  String? get backgroundImagePath => _backgroundImagePath;
  double get backgroundOpacity => _backgroundOpacity;

  /// 播放器背景模糊半径（px）。0 表示不模糊。
  ///
  /// 只作用于播放页封面背景，不影响应用全局背景图，与 [liquidGlassEnabled] 无关。
  double get playerBackgroundBlur => _playerBackgroundBlur;

  /// 切歌时背景与封面是否做交叉淡化过渡。
  ///
  /// 关闭后切歌即时切换，与改动前一致。默认开启。
  bool get coverCrossfadeEnabled => _coverCrossfadeEnabled;
  bool get landscapeEnabled => _landscapeEnabled;
  bool get carModeEnabled => _carModeEnabled;

  double get fontScale => _fontScale;
  double get carModeScale => _carModeScale;
  bool get isAutomotiveDevice => _isAutomotiveDevice;
  bool get liquidGlassEnabled => _liquidGlassEnabled;

  /// 是否使用了非默认种子色。
  bool get hasCustomSeedColor => _seedColor != const Color(0xFF1478FF);

  /// 检测是否为 Android Automotive 车机并缓存结果。
  /// 设备类型不变，启动时调用一次即可。须在 [load] 之前调用，
  /// 以便首次安装时据检测结果决定车机模式默认值。
  Future<void> detectAutomotive(DeviceInfoService deviceInfo) async {
    _isAutomotiveDevice = await deviceInfo.isAutomotive();
  }

  /// 加载持久化设置。
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final colorValue = prefs.getInt(_seedColorKey);
    if (colorValue != null) {
      _seedColor = Color(colorValue);
    }
    _backgroundEnabled = prefs.getBool(_bgEnabledKey) ?? false;
    _backgroundImagePath = prefs.getString(_bgImagePathKey);
    _landscapeEnabled = prefs.getBool(_landscapeEnabledKey) ?? false;
    // 首次安装（键不存在）：检测到车机则默认开启车机模式；
    // 否则默认关闭。用户手动开关过后键一定存在，永不覆盖用户选择。
    if (prefs.containsKey(_carModeEnabledKey)) {
      _carModeEnabled = prefs.getBool(_carModeEnabledKey) ?? false;
    } else {
      _carModeEnabled = _isAutomotiveDevice;
    }
    final savedFontScale = prefs.getDouble(_fontScaleKey);
    if (savedFontScale != null && fontScaleOptions.contains(savedFontScale)) {
      _fontScale = savedFontScale;
    } else {
      _fontScale = 1.0;
    }
    final opacity = prefs.getDouble(_bgOpacityKey);
    if (opacity != null) {
      _backgroundOpacity = opacity.clamp(0.0, 0.8);
    }
    final themeModeValue = prefs.getString(_themeModeKey);
    _liquidGlassEnabled = prefs.getBool(_liquidGlassEnabledKey) ?? true;
    final blur = prefs.get(_playerBgBlurKey);
    _playerBackgroundBlur = blur is num && blur.isFinite
        ? _normalizePlayerBlur(blur.toDouble())
        : (_liquidGlassEnabled ? defaultPlayerBackgroundBlur : 0.0);
    // 只在升级时沿用旧设置。此后切换视觉特效不再改写背景模糊。
    if (blur is! double || blur != _playerBackgroundBlur) {
      try {
        await prefs.setDouble(_playerBgBlurKey, _playerBackgroundBlur);
      } catch (error) {
        // 首帧前读取主题，迁移写入失败仍可使用这次读到的偏好。
        debugPrint(
          '[KA Music][theme] background blur migration failed: $error',
        );
      }
    }
    _coverCrossfadeEnabled = prefs.getBool(_coverCrossfadeEnabledKey) ?? true;
    _carModeScale = prefs.getDouble(_carModeScaleKey) ?? 1.15;
    if (themeModeValue != null) {
      _themeMode = switch (themeModeValue) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };
    }
    applyOrientations(AdaptiveLayout.isTabletByPlatform());
    notifyListeners();
  }

  @override
  void dispose() {
    if (identical(_instance, this)) {
      _instance = null;
    }
    super.dispose();
  }

  /// 设置全局外观模式（跟随系统/浅色/深色）。
  /// 设置是否启用液态玻璃动效。
  Future<void> setLiquidGlassEnabled(bool enabled) async {
    if (_liquidGlassEnabled == enabled) return;
    _liquidGlassEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_liquidGlassEnabledKey, enabled);
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    if (_themeMode == mode) return;
    _themeMode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_themeModeKey, mode.name);
    notifyListeners();
  }

  /// 设置全局种子色。
  Future<void> setSeedColor(Color color) async {
    if (_seedColor == color) return;
    _seedColor = color;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_seedColorKey, color.toARGB32());
    notifyListeners();
  }

  /// 开启/关闭自定义背景图。
  Future<void> setBackgroundEnabled(bool enabled) async {
    if (_backgroundEnabled == enabled) return;
    _backgroundEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bgEnabledKey, enabled);
    notifyListeners();
  }

  /// 开启/关闭横屏模式。
  Future<void> setLandscapeEnabled(bool enabled, bool isTablet) async {
    if (_landscapeEnabled == enabled) return;
    _landscapeEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_landscapeEnabledKey, enabled);
    applyOrientations(isTablet);
    notifyListeners();
  }

  /// 开启/关闭车机模式：横屏时启用左侧播放面板 + 顶栏布局，并放大文字。
  /// 关闭时回到普通横屏（NavigationRail），竖屏始终不受影响。
  Future<void> setFontScale(double scale) async {
    final clamped = fontScaleOptions.contains(scale) ? scale : 1.0;
    if (_fontScale == clamped) return;
    _fontScale = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_fontScaleKey, clamped);
    notifyListeners();
  }

  Future<void> setCarModeScale(double scale) async {
    final clamped = carModeScaleOptions.contains(scale) ? scale : 1.15;
    if (_carModeScale == clamped) return;
    _carModeScale = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_carModeScaleKey, clamped);
    notifyListeners();
  }

  Future<void> setCarModeEnabled(bool enabled) async {
    if (_carModeEnabled == enabled) return;
    _carModeEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_carModeEnabledKey, enabled);
    applyOrientations(AdaptiveLayout.isTabletByPlatform());
    notifyListeners();
  }

  /// 动态应用屏幕方向锁定/解锁。
  void applyOrientations(bool isTablet) {
    if (_lastAppliedIsTablet == isTablet &&
        _lastAppliedLandscapeEnabled == _landscapeEnabled &&
        _lastAppliedCarModeEnabled == _carModeEnabled) {
      return;
    }
    _lastAppliedIsTablet = isTablet;
    _lastAppliedLandscapeEnabled = _landscapeEnabled;
    _lastAppliedCarModeEnabled = _carModeEnabled;

    if (isTablet || _landscapeEnabled || _carModeEnabled) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
    }
  }

  /// 设置背景图路径（null 表示清除）。
  Future<void> setBackgroundImagePath(String? path) async {
    _backgroundImagePath = path;
    final prefs = await SharedPreferences.getInstance();
    if (path != null) {
      await prefs.setString(_bgImagePathKey, path);
    } else {
      await prefs.remove(_bgImagePathKey);
    }
    notifyListeners();
  }

  /// 设置背景透明度（0.0 ~ 0.8，值越大背景越明显）。
  Future<void> setBackgroundOpacity(double opacity) async {
    _backgroundOpacity = opacity.clamp(0.0, 0.8);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_bgOpacityKey, _backgroundOpacity);
    notifyListeners();
  }

  static double _normalizePlayerBlur(double value) {
    final bounded = value.clamp(0.0, maxPlayerBackgroundBlur);
    return (bounded / playerBackgroundBlurStep).round() *
        playerBackgroundBlurStep;
  }

  Future<void> setPlayerBackgroundBlur(double blur) async {
    if (!blur.isFinite) return;
    final bounded = _normalizePlayerBlur(blur);
    if (_playerBackgroundBlur == bounded) return;
    _playerBackgroundBlur = bounded;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_playerBgBlurKey, bounded);
    notifyListeners();
  }

  /// 开启/关闭切歌时的背景与封面交叉淡化过渡。
  Future<void> setCoverCrossfadeEnabled(bool enabled) async {
    if (_coverCrossfadeEnabled == enabled) return;
    _coverCrossfadeEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_coverCrossfadeEnabledKey, enabled);
    notifyListeners();
  }

  /// 仅从路径 basename 解析合法图片扩展名，避免父目录含点号（如 `com.kgka.music`）导致截断错误路径。
  @visibleForTesting
  static String extractBackgroundExtension(String filePath) {
    final normalized = filePath.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    final baseName = slash >= 0 ? normalized.substring(slash + 1) : normalized;
    final dot = baseName.lastIndexOf('.');
    if (dot <= 0 || dot == baseName.length - 1) return '.jpg';
    final ext = baseName.substring(dot);
    if (!RegExp(r'^\.[a-zA-Z0-9]{1,8}$').hasMatch(ext)) return '.jpg';
    return ext.toLowerCase();
  }

  /// 从相册选择图片并复制到应用永久目录。
  ///
  /// 返回是否成功设置。
  Future<bool> pickAndSetBackgroundImage() async {
    // 延迟导入避免非必要平台初始化
    final ImagePicker picker = ImagePicker();
    final xFile = await picker.pickImage(
      source: ImageSource.gallery,
      imageQuality: 90,
    );
    if (xFile == null) return false;

    final sourceFile = File(xFile.path);
    if (!await sourceFile.exists()) return false;

    // 复制到应用文档目录，使用时间戳文件名避免复用同路径命中旧 ImageCache。
    final docsDir = await getApplicationDocumentsDirectory();
    final ext = extractBackgroundExtension(xFile.path);
    final permanentPath =
        '${docsDir.path}${Platform.pathSeparator}bg_custom_${DateTime.now().millisecondsSinceEpoch}$ext';
    await sourceFile.copy(permanentPath);

    final previousPath = _backgroundImagePath;
    await setBackgroundImagePath(permanentPath);
    if (!_backgroundEnabled) {
      await setBackgroundEnabled(true);
    }
    if (previousPath != null && previousPath != permanentPath) {
      FileImage(File(previousPath)).evict();
      try {
        final prevFile = File(previousPath);
        if (await prevFile.exists()) {
          await prevFile.delete();
        }
      } catch (_) {}
    }
    return true;
  }

  /// 清除自定义背景图。
  Future<void> clearBackgroundImage() async {
    final path = _backgroundImagePath;
    if (path != null) {
      FileImage(File(path)).evict();
      try {
        final file = File(path);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
    await setBackgroundImagePath(null);
    await setBackgroundEnabled(false);
  }
}

/// 预设颜色项。
class _PresetColor {
  const _PresetColor({required this.name, required this.color});

  final String name;
  final Color color;
}
