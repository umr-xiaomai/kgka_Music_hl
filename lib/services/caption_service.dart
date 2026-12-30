import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Windows 主窗口「下沉式标题栏」的几何与按钮动作。
///
/// 背景
/// ====
///
/// Windows 原生标题栏在深色主题下是一条纯黑横带，而且 Win10 无法改色
/// （`DwmSetWindowAttribute(DWMWA_CAPTION_COLOR)` 在本机返回 E_INVALIDARG，
/// 那些属性是 Win11 22000+ 才有的）。它会和下方的应用顶栏构成两条平行横带。
///
/// runner 侧已经把 caption 从非客户区变成客户区（见 `windows/runner/caption.h`
/// 的完整说明），因此这里要做的只有两件事：
///
/// 1. 在窗口内容的最顶端预留一条与原生 caption **完全等高**的区域，
///    并在里面画出窗口按钮；
/// 2. 把「最小化 / 最大化 / 关闭」三个动作回传给原生执行。
///
/// 为什么不自己算几何
/// ================
///
/// 高度由原生按系统度量算出（96 DPI 下是 31px），按钮槽宽由原生固定。
/// Dart 只通过 [getMetrics] 读取，绝不自己用常量猜——一旦猜错，要么留缝，
/// 要么和内容重叠，而这两种正是本次要消除的问题。
class CaptionService {
  CaptionService();

  static const MethodChannel _channel = MethodChannel('kgka_music_hl/caption');

  /// 「透明窗口顶栏」设置的持久化键。
  ///
  /// 与其它设置项一样使用 `settings.` 前缀，便于一起排查。
  static const String enabledKey = 'settings.caption_bar_enabled';

  static bool get isSupported {
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.windows;
  }

  /// 顶栏几何（物理像素）。
  ///
  /// `null` 表示原生模块不可用（非 Windows，或还没装好），调用方应当退回
  /// 「不预留、不画按钮」的行为。
  Future<CaptionMetrics?> getMetrics() async {
    if (!isSupported) return null;
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'getMetrics',
      );
      if (result == null) return null;
      return _parseMetrics(result);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      debugPrint('[KA Music][caption] getMetrics failed: $error');
      return null;
    }
  }

  /// 解析原生下发的几何：优先用原生附带的 `dpi` 换算像素比，避免在
  /// WM_DPICHANGED 期间 FlutterView 尚未更新 DPR 时「新物理像素 ÷ 旧 DPR」。
  CaptionMetrics? _parseMetrics(Map<dynamic, dynamic> result) {
    final height = result['captionHeight'];
    final width = result['buttonWidth'];
    if (height is! int || width is! int) return null;
    if (height <= 0 || width <= 0) return null;
    final rawDpi = result['dpi'];
    final dpi = rawDpi is num ? rawDpi.toDouble() : null;
    return CaptionMetrics(
      heightPx: height,
      buttonWidthPx: width,
      devicePixelRatio: (dpi != null && dpi > 0) ? dpi / 96.0 : _devicePixelRatio,
    );
  }

  /// 当前主窗口的像素比。
  ///
  /// 为什么不用 `MediaQuery.of(context).devicePixelRatio`：几何是在 App 根部
  /// 一次性读取的，那时还不一定有可用的 MediaQuery；而这个值必须与原生算
  /// 高度用的 DPI 一致，用平台视图的像素比才对应同一个显示器。
  double get _devicePixelRatio {
    if (!isSupported) return 1.0;
    final views = PlatformDispatcher.instance.views;
    if (views.isEmpty) return 1.0;
    final ratio = views.first.devicePixelRatio;
    return ratio <= 0 ? 1.0 : ratio;
  }

  Future<void> minimize() => _invoke('minimize');

  /// 开始拖动窗口。
  ///
  /// 顶栏对外是普通客户区（原因见 `windows/runner/caption.cpp` 的说明），
  /// 所以拖动要主动发起：用户按住顶栏并移动超过阈值后调用一次，
  /// 之后由 Windows 自己的移动循环接管（贴边吸附等行为都保留）。
  Future<void> startDragMove() => _invoke('startDragMove');

  Future<void> toggleMaximize() => _invoke('toggleMaximize');

  /// 关闭窗口。
  ///
  /// 原生侧发的是 `WM_CLOSE`，因此会完整经过窗口原有的关闭流程，
  /// 与点系统关闭按钮的行为完全一致。
  Future<void> close() => _invoke('close');

  Future<void> _invoke(String method) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>(method);
    } on MissingPluginException {
      debugPrint('[KA Music][caption] native caption module unavailable');
    } on PlatformException catch (error) {
      debugPrint('[KA Music][caption] $method failed: $error');
    }
  }

  /// 注册原生侧的事件推送。
  ///
  /// 幂等：重复调用只注册一次。
  Future<void> initialize() async {
    if (!isSupported) return;
    if (_handlerRegistered) return;
    _channel.setMethodCallHandler(_handleCall);
    _handlerRegistered = true;
  }

  bool _handlerRegistered = false;

  /// 注销静态通道上的回调并清空监听器（见 WindowService.dispose 的说明）。
  void dispose() {
    onMaximizedChanged = null;
    onMetricsChanged = null;
    if (_handlerRegistered) {
      _channel.setMethodCallHandler(null);
      _handlerRegistered = false;
    }
  }

  /// 窗口最大化状态变化回调。
  ///
  /// 原生侧在 WM_SIZE 里判断状态是否**真的**变了才推送，因此这里不会收到
  /// 重复回调（拖拽缩放会连续触发几十次 WM_SIZE，但状态没变就不发）。
  void Function(bool maximized)? onMaximizedChanged;

  /// DPI 变化后的新度量。
  ///
  /// 跨显示器拖动（100% → 150%）或改系统缩放时，原生侧按新 DPI 重算顶栏
  /// 高度与按钮宽度后推过来。不接这个回调的话，Dart 侧仍按旧度量布局，
  /// 顶栏会留空隙或压住内容。
  void Function(CaptionMetrics metrics)? onMetricsChanged;

  Future<dynamic> _handleCall(MethodCall call) async {
    if (call.method == 'onMaximizedChanged') {
      final args = call.arguments;
      if (args is Map && args['maximized'] is bool) {
        onMaximizedChanged?.call(args['maximized'] as bool);
      }
    } else if (call.method == 'onMetricsChanged') {
      final args = call.arguments;
      if (args is Map) {
        final metrics = _parseMetrics(args);
        if (metrics != null) onMetricsChanged?.call(metrics);
      }
    }
    return null;
  }

  /// 查询当前是否最大化。
  ///
  /// 启动时用：原生只在「状态变化」时推送，若窗口一创建就是最大化
  /// （上面一次退出时是最大化状态），不会有推送，必须主动问一次。
  Future<bool> queryMaximized() async {
    if (!isSupported) return false;
    try {
      final result = await _channel.invokeMethod<bool>('isMaximized');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 读取「透明窗口顶栏」设置。默认关闭（使用系统原生标题栏）。
  static Future<bool> isEnabled() async {
    if (!isSupported) return false;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(enabledKey) ?? false;
  }

  /// 持久化「透明窗口顶栏」设置。
  ///
  /// 只写盘，不通知原生：原生侧在窗口创建时就已经定下来了，改动要重启才生效。
  static Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(enabledKey, enabled);
  }

  /// 把「是否下沉标题栏」同步给原生侧。
  ///
  /// 必须在 `runApp` 之前调用：原生窗口在首帧完成时才显示（runner 的
  /// `SetNextFrameCallback`），此时决定这一趟运行用原生标题栏还是透明顶栏，
  /// 不会出现「先显示原生标题栏、再下沉」的闪烁。
  ///
  /// 关闭时原生侧**什么都不做**（窗口创建时本来就没安装，不是「卸载」）——
  /// 运行中改设置一律要重启才生效。
  static Future<void> applyNativeEnabled(bool enabled) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('setEnabled', {'enabled': enabled});
    } on MissingPluginException {
      debugPrint('[KA Music][caption] native caption module unavailable');
    } on PlatformException catch (error) {
      debugPrint('[KA Music][caption] setEnabled failed: $error');
    }
  }
}

/// 顶栏几何，全部换算成逻辑像素后交给 widget 层使用。
class CaptionMetrics {
  const CaptionMetrics({
    required this.heightPx,
    required this.buttonWidthPx,
    required this.devicePixelRatio,
  });

  /// 顶栏高度（物理像素）。
  final int heightPx;

  /// 单个窗口按钮的宽度（物理像素）。
  final int buttonWidthPx;

  /// 读取时的像素比。
  final double devicePixelRatio;

  /// 顶栏高度（逻辑像素）。
  ///
  /// 必须向上取整到 0.5 的倍数：Flutter 的布局按逻辑像素进行，若这里向下
  /// 取整，预留区域会比原生顶栏矮一点点，下面那 1px 就会露出未被覆盖的区域。
  double get height {
    final logical = heightPx / devicePixelRatio;
    return (logical * 2).ceilToDouble() / 2;
  }

  /// 单个窗口按钮宽度（逻辑像素）。
  double get buttonWidth => buttonWidthPx / devicePixelRatio;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CaptionMetrics &&
          other.heightPx == heightPx &&
          other.buttonWidthPx == buttonWidthPx &&
          other.devicePixelRatio == devicePixelRatio;

  @override
  int get hashCode => Object.hash(heightPx, buttonWidthPx, devicePixelRatio);
}
