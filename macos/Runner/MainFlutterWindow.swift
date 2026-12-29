import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private static let frameAutosaveKey = "KAMusicMainWindowFrame"
  private var hideAfterExitingFullScreen = false

  private var flutterViewController: FlutterViewController?
  private var sidebarEffectView: NSVisualEffectView?
  private var sidebarGlassRequestedVisible = false
  private var sidebarGlassFlutterRect: NSRect?
  private var sidebarGlassCornerRadius: CGFloat = 24
  private var cachedMaskCornerRadius: CGFloat?
  private var cachedMaskImage: NSImage?
  private var isInFullScreen = false

  func cancelPendingHideAfterFullScreen() {
    hideAfterExitingFullScreen = false
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    flutterViewController.backgroundColor = .clear

    // 透明窗口背板 + 容器视图：将原生 NSVisualEffectView 置于 FlutterView 下方，
    // 让 Flutter 镂空的悬浮 Dock 圆角区域直接透出系统级 behindWindow 毛玻璃。
    let containerView = NSView(frame: self.contentRect(forFrameRect: self.frame))
    containerView.wantsLayer = true
    containerView.autoresizingMask = [.width, .height]

    let sidebarEffectView = NSVisualEffectView(frame: .zero)
    sidebarEffectView.material = .sidebar
    sidebarEffectView.blendingMode = .behindWindow
    sidebarEffectView.state = .active
    sidebarEffectView.wantsLayer = true
    sidebarEffectView.layer?.masksToBounds = true
    if #available(macOS 10.15, *) {
      sidebarEffectView.layer?.cornerCurve = .continuous
    }
    sidebarEffectView.isHidden = true
    containerView.addSubview(sidebarEffectView)

    let containerViewController = NSViewController()
    containerViewController.view = containerView
    containerViewController.addChild(flutterViewController)
    flutterViewController.view.frame = containerView.bounds
    flutterViewController.view.autoresizingMask = [.width, .height]
    containerView.addSubview(
      flutterViewController.view,
      positioned: .above,
      relativeTo: sidebarEffectView
    )

    self.contentViewController = containerViewController
    self.flutterViewController = flutterViewController
    self.sidebarEffectView = sidebarEffectView

    self.isOpaque = false
    self.backgroundColor = .clear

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
    self.makeFirstResponder(flutterViewController.view)
  }

  /// 由 Flutter 侧同步悬浮 Dock 的可见性、窗口坐标系矩形（左上角原点）和圆角半径。
  func updateSidebarGlass(visible: Bool, rect: NSRect?, cornerRadius: CGFloat) {
    sidebarGlassRequestedVisible = visible
    if let rect = rect {
      sidebarGlassFlutterRect = rect
    }
    sidebarGlassCornerRadius = max(0, cornerRadius)
    applySidebarGlassLayout()
  }

  private func applySidebarGlassLayout() {
    guard let effectView = sidebarEffectView,
          let containerView = self.contentView else {
      return
    }
    let shouldShow =
      sidebarGlassRequestedVisible && !isInFullScreen && !self.styleMask.contains(.fullScreen)
    guard shouldShow,
          let flutterRect = sidebarGlassFlutterRect,
          flutterRect.width > 0,
          flutterRect.height > 0 else {
      effectView.isHidden = true
      return
    }

    // Flutter 逻辑坐标原点在左上角，AppKit NSView 默认非翻转坐标原点在左下角。
    let containerHeight = containerView.bounds.height
    let flippedY = containerHeight - flutterRect.origin.y - flutterRect.size.height
    let targetFrame = NSRect(
      x: flutterRect.origin.x,
      y: flippedY,
      width: flutterRect.size.width,
      height: flutterRect.size.height
    )
    if effectView.frame != targetFrame {
      effectView.frame = targetFrame
    }
    effectView.layer?.cornerRadius = sidebarGlassCornerRadius
    effectView.layer?.masksToBounds = true
    if #available(macOS 10.15, *) {
      effectView.layer?.cornerCurve = .continuous
    }
    if cachedMaskCornerRadius != sidebarGlassCornerRadius || cachedMaskImage == nil {
      cachedMaskCornerRadius = sidebarGlassCornerRadius
      cachedMaskImage = Self.makeRoundedMaskImage(cornerRadius: sidebarGlassCornerRadius)
    }
    effectView.maskImage = cachedMaskImage
    effectView.isHidden = false
  }

  private static func makeRoundedMaskImage(cornerRadius: CGFloat) -> NSImage {
    let radius = max(0, cornerRadius)
    let edge = max(1, ceil(radius))
    let side = edge * 2 + 1
    let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
      return true
    }
    image.capInsets = NSEdgeInsets(top: edge, left: edge, bottom: edge, right: edge)
    image.resizingMode = .stretch
    return image
  }

  func windowDidResize(_ notification: Notification) {
    applySidebarGlassLayout()
  }

  func windowWillEnterFullScreen(_ notification: Notification) {
    isInFullScreen = true
    applySidebarGlassLayout()
    MacOSPlatformBridge.shared.notifyFullScreenChanged(true)
  }

  func windowDidEnterFullScreen(_ notification: Notification) {
    isInFullScreen = true
    applySidebarGlassLayout()
    MacOSPlatformBridge.shared.notifyFullScreenChanged(true)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    MacOSPlatformBridge.shared.stopSongRecognition()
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
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    isInFullScreen = false
    applySidebarGlassLayout()
    MacOSPlatformBridge.shared.notifyFullScreenChanged(false)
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
