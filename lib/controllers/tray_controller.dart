import 'dart:async';

import 'package:flutter/foundation.dart';

import 'auth_controller.dart';
import 'player_controller.dart';
import '../models/music_models.dart';
import '../models/tray_menu.dart';
import '../services/tray_service.dart';
import '../services/window_service.dart';

/// 把托盘菜单与播放器/收藏状态接起来。
///
/// 设计要点
/// ========
///
/// 1. **不往 PlayerController 里加任何字段。** 托盘只读现有的 getter
///    （systemMediaSong / isPlaying / playbackMode / playbackModeLabel），动作
///    也全部复用现有方法（togglePlay / next / previous / cyclePlaybackMode）。
///    曲目统一取 [PlayerController.systemMediaSong]（已发布到系统媒体的曲目），
///    与通知、小部件同源：切歌失败时它仍是正在播放的那一首。
///    这是「不引入额外逻辑问题」的关键：托盘没有自己的播放状态，就不可能
///    出现「托盘说在播、其实已暂停」这类不一致。
///
/// 2. **菜单下发要节流。** PlayerController 的 notifyListeners 频率不低
///    （位置更新走独立的 positionNotifier，但状态变化仍会全量广播）。
///    如果每次通知都重建一次原生菜单，会出现频繁的 DestroyMenu/CreatePopupMenu。
///    这里用防抖 + 内容比对两道闸：内容没变时连 IPC 都不发。
///
/// 3. **收藏复用与界面完全相同的守卫。** 未登录 / 音源不支持 / 收藏列表
///    未加载时，菜单项直接置灰，而不是点了才弹提示——托盘没有 Toast 的
///    展示位置（窗口可能是隐藏的）。
class TrayController {
  TrayController({
    required PlayerController player,
    required AuthController auth,
    required TrayService tray,
    required WindowService window,
    required VoidCallback onQuit,
    VoidCallback? onUnavailable,
  })  : _player = player,
        _auth = auth,
        _tray = tray,
        _window = window,
        _onQuit = onQuit,
        _onUnavailable = onUnavailable;

  final PlayerController _player;
  final AuthController _auth;
  final TrayService _tray;
  final WindowService _window;

  /// 真正退出应用的回调。由 main.dart 注入——退出要做「落盘 + 重投 WM_CLOSE」，
  /// 这两件事只有应用根部知道顺序（见 main.dart 的 _quitApplication）。
  final VoidCallback _onQuit;

  /// 托盘图标在运行中不可用（如资源管理器重启后重建失败）时通知应用根。
  /// 根状态据此撤掉隐藏策略并把窗口恢复可见，避免用户找不到窗口。
  final VoidCallback? _onUnavailable;

  /// 菜单内容防抖窗口。
  ///
  /// 300ms 足够把「切歌引发的连续 notifyListeners」合并成一次下发，
  /// 又不会让用户感到菜单状态滞后。
  static const Duration _menuDebounce = Duration(milliseconds: 300);

  Timer? _menuTimer;

  /// 上一次真正下发的菜单签名，用于跳过无变化的 IPC。
  String? _lastMenuSignature;

  /// 上一次下发的 tooltip，用于跳过无变化的 IPC。
  String? _lastToolTip;

  bool _disposed = false;

  bool get isActive => _trayInitialized;

  bool _trayInitialized = false;

  /// 初始化托盘：挂图标、接线、下发首版菜单。
  ///
  /// 返回托盘是否可用。不可用时整个控制器退化为空操作，
  /// 调用方不需要再判断平台。
  Future<bool> initialize() async {
    if (!TrayService.isSupported) return false;

    _tray.onAction = _handleAction;
    _tray.onActivate = _handleActivate;
    _tray.onUnavailable = _handleUnavailable;

    final available = await _tray.initialize();
    // 初始化是异步的：等待期间控制器可能已被 dispose（页面卸载、托盘重建）。
    // 此时不能再挂监听或刷菜单，否则会在已释放的控制器上派发。
    if (_disposed) return false;
    if (!available) {
      // 安装失败主动回滚：断开原生事件回调并下发幂等 remove（确保原生侧
      // removed_ = true），即使调用方忘记 dispose 也不残留半初始化状态。
      _tray.onAction = null;
      _tray.onActivate = null;
      _tray.onUnavailable = null;
      await _tray.remove();
      return false;
    }
    _trayInitialized = true;

    // 状态变化后刷新菜单与 tooltip。
    _player.addListener(_scheduleRefresh);
    _auth.addListener(_scheduleRefresh);

    await _refresh(force: true);
    return !_disposed;
  }

  void _handleUnavailable() {
    if (_disposed || !_trayInitialized) return;
    _onUnavailable?.call();
  }

  void _scheduleRefresh() {
    if (_disposed || !_trayInitialized) return;
    _menuTimer?.cancel();
    _menuTimer = Timer(_menuDebounce, () => unawaited(_refresh()));
  }

  /// 按当前状态重建菜单与 tooltip。
  ///
  /// [force] 为 true 时即使内容没变也下发（初始化用）。
  Future<void> _refresh({bool force = false}) async {
    if (_disposed || !_trayInitialized) return;

    final items = _buildMenu();
    final signature = _signatureOf(items);
    if (force || signature != _lastMenuSignature) {
      _lastMenuSignature = signature;
      await _tray.setMenu(items);
    }

    final tooltip = _buildToolTip();
    if (force || tooltip != _lastToolTip) {
      _lastToolTip = tooltip;
      await _tray.setToolTip(tooltip);
    }
  }

  /// 菜单签名：把「会影响显示结果」的字段拼成一个字符串。
  ///
  /// 只包含 action / label / enabled，不包含其它状态——这样拖动进度条之类
  /// 的高频变化不会触发菜单重建。
  String _signatureOf(List<TrayMenuItem> items) {
    final buffer = StringBuffer();
    for (final item in items) {
      buffer
        ..write(item.action?.name ?? '-')
        ..write('|')
        ..write(item.label)
        ..write('|')
        ..write(item.enabled ? '1' : '0')
        ..write(';');
    }
    return buffer.toString();
  }

  String _buildToolTip() {
    final song = _player.systemMediaSong;
    if (song == null) return 'KA Music';
    final artist = song.artist.trim();
    final title = song.title.trim();
    if (artist.isEmpty) return 'KA Music - $title';
    return 'KA Music - $title / $artist';
  }

  List<TrayMenuItem> _buildMenu() {
    // 与系统媒体通知、小部件保持一致，读「已经成功加载到引擎」的曲目，
    // 而不是控制器里先一步指向的待加载曲目。切歌失败时后者已经变成 B，
    // 但实际仍在播放 A，托盘文案与收藏都必须落在 A 上。
    final song = _player.systemMediaSong;
    final hasSong = song != null;
    final canFavorite = hasSong && _canFavorite(song);
    final liked = hasSong && _auth.isLiked(song);

    return [
      TrayMenuItem(
        action: TrayAction.togglePlay,
        // 没有歌时「播放」没有意义，直接置灰，避免点了没反应。
        label: _player.isPlaying ? '暂停' : '播放',
        enabled: hasSong,
      ),
      TrayMenuItem(
        action: TrayAction.previous,
        label: '上一首',
        enabled: hasSong,
      ),
      TrayMenuItem(
        action: TrayAction.next,
        label: '下一首',
        enabled: hasSong,
      ),
      const TrayMenuItem.separator(),
      TrayMenuItem(
        action: TrayAction.toggleFavorite,
        // 文案带上当前状态，用户不必打开窗口就知道是否已收藏。
        label: liked ? '取消收藏' : '收藏歌曲',
        enabled: canFavorite,
      ),
      TrayMenuItem(
        action: TrayAction.cyclePlaybackMode,
        // label 里带当前模式：托盘菜单在此处承担「状态显示 + 切换」双重职责，
        // 这也是不引入 checkbox 的原因（Windows 各版本对菜单勾选的渲染
        // 不一致，而文本在任何主题下都清晰）。
        label: '播放模式：${_player.playbackModeLabel}',
        enabled: true,
      ),
      const TrayMenuItem.separator(),
      const TrayMenuItem(
        action: TrayAction.showWindow,
        label: '显示主界面',
      ),
      const TrayMenuItem(
        action: TrayAction.quit,
        label: '退出 KA Music',
      ),
    ];
  }

  /// 是否允许收藏当前歌曲。
  ///
  /// 与 `FavoriteAction.canToggle` + `main.dart:_toggleFavoriteFromControls`
  /// 的守卫保持一致：音源必须是酷狗、必须有 hash、必须已登录、
  /// 「我喜欢」歌单必须已加载。三者任一不满足就置灰。
  bool _canFavorite(Song song) {
    if (song.source != SongSource.kugou) return false;
    if (song.hash.trim().isEmpty) return false;
    if (song.hash.startsWith('ne_')) return false;
    if (!_auth.isLoggedIn) return false;
    if (_auth.likedPlaylist == null) return false;
    if (_auth.isLikePending(song)) return false;
    return true;
  }

  void _handleAction(TrayAction action) {
    if (_disposed) return;
    switch (action) {
      case TrayAction.togglePlay:
        unawaited(_player.togglePlay());
      case TrayAction.previous:
        unawaited(_player.previous());
      case TrayAction.next:
        unawaited(_player.next());
      case TrayAction.toggleFavorite:
        unawaited(_toggleFavorite());
      case TrayAction.cyclePlaybackMode:
        _player.cyclePlaybackMode();
      case TrayAction.showWindow:
        unawaited(_window.show());
      case TrayAction.quit:
        _onQuit();
    }
  }

  void _handleActivate() {
    if (_disposed) return;
    // 左键单击 = 显示主界面。与菜单里的「显示主界面」同义，
    // 这是 Windows 托盘图标的通用约定。
    unawaited(_window.show());
  }

  Future<void> _toggleFavorite() async {
    final song = _player.systemMediaSong;
    if (song == null) return;
    // 再判一次：菜单可能是上一次状态渲染的结果（防抖窗口内状态变了）。
    // 这里不弹提示——窗口可能是隐藏的，Toast 要等窗口恢复才可见，
    // 那时提示已经过期且莫名其妙。
    if (!_canFavorite(song)) return;
    try {
      await _auth.toggleLike(song);
    } catch (error) {
      debugPrint('[KA Music][tray] toggle favorite failed: $error');
    }
  }

  /// 释放资源。
  ///
  /// 退出前必须调用 [remove]：否则进程结束后任务栏会残留一个点不掉的图标，
  /// 直到用户把鼠标划过它。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _menuTimer?.cancel();
    _menuTimer = null;

    if (_trayInitialized) {
      _player.removeListener(_scheduleRefresh);
      _auth.removeListener(_scheduleRefresh);
      _trayInitialized = false;
    }

    _tray.onAction = null;
    _tray.onActivate = null;
    _tray.onUnavailable = null;
    await _tray.remove();
  }
}
