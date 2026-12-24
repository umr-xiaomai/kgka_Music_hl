import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // 音乐播放器点击关闭按钮仅隐藏窗口，保持后台播放；仅 Cmd+Q / 退出菜单终止进程。
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag || mainFlutterWindow?.isVisible != true || mainFlutterWindow?.isMiniaturized == true {
      showMainWindow()
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  override func application(_ application: NSApplication, open urls: [URL]) {
    for url in urls {
      MacOSPlatformBridge.shared.handleIncomingUrl(url.absoluteString)
    }
  }

  override func applicationWillTerminate(_ notification: Notification) {
    MacOSPlatformBridge.shared.cleanup()
  }

  func showMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    if let window = mainFlutterWindow {
      (window as? MainFlutterWindow)?.cancelPendingHideAfterFullScreen()
      if window.isMiniaturized {
        window.deminiaturize(nil)
      }
      window.makeKeyAndOrderFront(nil)
    }
  }

  @IBAction func showMainWindowAction(_ sender: Any?) {
    showMainWindow()
  }

  // MARK: - MainMenu IBActions

  @IBAction func openPreferences(_ sender: Any?) {
    showMainWindow()
    MacOSPlatformBridge.shared.dispatchMenuCommand("openPreferences")
  }

  @IBAction func openSearch(_ sender: Any?) {
    showMainWindow()
    MacOSPlatformBridge.shared.dispatchMenuCommand("openSearch")
  }

  @IBAction func togglePlayback(_ sender: Any?) {
    MacOSPlatformBridge.shared.dispatchMenuCommand("togglePlay")
  }

  @IBAction func previousTrack(_ sender: Any?) {
    MacOSPlatformBridge.shared.dispatchMenuCommand("previous")
  }

  @IBAction func nextTrack(_ sender: Any?) {
    MacOSPlatformBridge.shared.dispatchMenuCommand("next")
  }

  @IBAction func volumeUp(_ sender: Any?) {
    MacOSPlatformBridge.shared.dispatchMenuCommand("volumeUp")
  }

  @IBAction func volumeDown(_ sender: Any?) {
    MacOSPlatformBridge.shared.dispatchMenuCommand("volumeDown")
  }

  @IBAction func toggleMute(_ sender: Any?) {
    MacOSPlatformBridge.shared.dispatchMenuCommand("toggleMute")
  }

  @IBAction func toggleMenuBarLyrics(_ sender: Any?) {
    MacOSPlatformBridge.shared.dispatchMenuCommand("toggleLyrics")
  }
}
