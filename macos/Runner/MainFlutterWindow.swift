import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private static let frameAutosaveKey = "KAMusicMainWindowFrame"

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

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    // 关闭主窗口时隐藏而非销毁，保持后台音频和状态栏歌词持续运行；
    // 同时立刻释放屏幕常亮断言，避免后台播放数小时导致显示器无法自动休眠。
    sender.orderOut(nil)
    MacOSPlatformBridge.shared.refreshDisplaySleepAssertion()
    return false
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
