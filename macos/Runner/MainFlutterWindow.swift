import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private static let frameAutosaveKey = "KAMusicMainWindowFrame"
  private var hideAfterExitingFullScreen = false

  func cancelPendingHideAfterFullScreen() {
    hideAfterExitingFullScreen = false
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // 沉浸式透明标题栏：保留原生红黄绿控制灯，内容区铺满窗口顶部。
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true
    self.styleMask.insert(.fullSizeContentView)
    self.isMovableByWindowBackground = false
    self.minSize = NSSize(width: 840, height: 580)

    if !self.setFrameUsingName(Self.frameAutosaveKey) {
      self.setContentSize(NSSize(width: 1080, height: 720))
      self.center()
    }
    self.setFrameAutosaveName(Self.frameAutosaveKey)
    self.delegate = self

    RegisterGeneratedPlugins(registry: flutterViewController)
    MacOSPlatformBridge.shared.attach(window: self, controller: flutterViewController)

    super.awakeFromNib()
  }

  override func zoom(_ sender: Any?) {
    MacOSPlatformBridge.shared.beginWindowZoom()
    super.zoom(sender)
  }

  override func performZoom(_ sender: Any?) {
    MacOSPlatformBridge.shared.beginWindowZoom()
    super.performZoom(sender)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    MacOSPlatformBridge.shared.stopSongRecognition()
    MacOSPlatformBridge.shared.resetWindowResizeState(notifyFlutter: true)
    // 原生全屏窗口直接 orderOut 会留下纯黑幽灵 Space，先退出全屏再隐藏。
    if sender.styleMask.contains(.fullScreen) {
      hideAfterExitingFullScreen = true
      sender.toggleFullScreen(nil)
      return false
    }
    // 关闭主窗口时隐藏而非销毁，保持后台音频和状态栏歌词持续运行；
    // 同时立刻释放屏幕常亮断言，避免后台播放数小时导致显示器无法自动休眠。
    sender.orderOut(nil)
    MacOSPlatformBridge.shared.refreshDisplaySleepAssertion()
    return false
  }

  func windowWillClose(_ notification: Notification) {
    MacOSPlatformBridge.shared.stopSongRecognition()
    MacOSPlatformBridge.shared.resetWindowResizeState(notifyFlutter: true)
  }

  func windowWillStartLiveResize(_ notification: Notification) {
    MacOSPlatformBridge.shared.handleWindowWillStartLiveResize()
  }

  func windowDidEndLiveResize(_ notification: Notification) {
    MacOSPlatformBridge.shared.handleWindowDidEndLiveResize()
  }

  func windowDidResize(_ notification: Notification) {
    MacOSPlatformBridge.shared.handleWindowDidResize()
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    if hideAfterExitingFullScreen {
      hideAfterExitingFullScreen = false
      self.orderOut(nil)
    }
    MacOSPlatformBridge.shared.refreshDisplaySleepAssertion()
  }

  // 台前调度收起窗口时，isVisible 仍为 true，也可能不触发 didMiniaturize。
  // 按键盘焦点同步，保留 Flutter 的常亮意图，窗口重新获得焦点时再判断。
  func windowDidResignKey(_ notification: Notification) {
    MacOSPlatformBridge.shared.refreshDisplaySleepAssertion()
  }

  func windowDidBecomeKey(_ notification: Notification) {
    MacOSPlatformBridge.shared.refreshDisplaySleepAssertion()
  }

  func windowDidMiniaturize(_ notification: Notification) {
    MacOSPlatformBridge.shared.refreshDisplaySleepAssertion()
  }

  func windowDidDeminiaturize(_ notification: Notification) {
    MacOSPlatformBridge.shared.refreshDisplaySleepAssertion()
  }
}
