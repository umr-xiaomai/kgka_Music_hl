import Cocoa
import FlutterMacOS
import IOKit.pwr_mgt

/// macOS 原生平台桥接：
/// 1. `kgka_music_hl/deep_link` — `kgka://` URL Scheme 冷启动与运行期转发
/// 2. `kgka_music_hl/screen` — `IOPMAssertion` 播放页阻止显示器休眠
/// 3. `kgka_music_hl/desktop_lyrics` — 系统顶部菜单栏实时歌词与快捷播控 (`NSStatusItem`)
/// 4. `kgka_music_hl/macos_system` — 访达定位、透明顶栏拖拽/缩放及主菜单指令转发
final class MacOSPlatformBridge: NSObject {
  static let shared = MacOSPlatformBridge()

  private weak var window: NSWindow?
  private var deepLinkChannel: FlutterMethodChannel?
  private var screenChannel: FlutterMethodChannel?
  private var desktopLyricsChannel: FlutterMethodChannel?
  private var macosSystemChannel: FlutterMethodChannel?

  private var pendingInitialLink: String?
  private var deepLinkReady = false

  private var pendingMenuCommands: [String] = []
  private var menuChannelReady = false

  // Display sleep prevention (IOKit)
  private var displaySleepAssertionID: IOPMAssertionID = 0
  private var hasDisplaySleepAssertion = false
  private var desiredKeepScreenOn = false

  // Top menu bar status item lyrics
  private var statusItem: NSStatusItem?
  private var currentTitle: String = ""
  private var currentArtist: String = ""
  private var currentLyric: String = ""
  private var isPlaying: Bool = false
  private weak var songInfoMenuItem: NSMenuItem?
  private weak var playPauseMenuItem: NSMenuItem?

  private override init() {
    super.init()
  }

  func attach(window: NSWindow, controller: FlutterViewController) {
    self.window = window
    let messenger = controller.engine.binaryMessenger

    let deepLink = FlutterMethodChannel(
      name: "kgka_music_hl/deep_link",
      binaryMessenger: messenger
    )
    deepLink.setMethodCallHandler { [weak self] call, result in
      self?.handleDeepLinkCall(call, result: result)
    }
    self.deepLinkChannel = deepLink

    let screen = FlutterMethodChannel(
      name: "kgka_music_hl/screen",
      binaryMessenger: messenger
    )
    screen.setMethodCallHandler { [weak self] call, result in
      self?.handleScreenCall(call, result: result)
    }
    self.screenChannel = screen

    let lyrics = FlutterMethodChannel(
      name: "kgka_music_hl/desktop_lyrics",
      binaryMessenger: messenger
    )
    lyrics.setMethodCallHandler { [weak self] call, result in
      self?.handleDesktopLyricsCall(call, result: result)
    }
    self.desktopLyricsChannel = lyrics

    let macosSystem = FlutterMethodChannel(
      name: "kgka_music_hl/macos_system",
      binaryMessenger: messenger
    )
    macosSystem.setMethodCallHandler { [weak self] call, result in
      self?.handleMacOSSystemCall(call, result: result)
    }
    self.macosSystemChannel = macosSystem
  }

  func cleanup() {
    desiredKeepScreenOn = false
    refreshDisplaySleepAssertion()
    removeStatusBarLyrics(notifyFlutter: false)
  }

  // MARK: - Deep Link (`kgka_music_hl/deep_link`)

  func handleIncomingUrl(_ urlString: String) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.deepLinkReady, let channel = self.deepLinkChannel {
        channel.invokeMethod("onDeepLink", arguments: urlString)
      } else {
        self.pendingInitialLink = urlString
      }
    }
  }

  private func handleDeepLinkCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getInitialLink":
      deepLinkReady = true
      let initial = pendingInitialLink
      pendingInitialLink = nil
      result(initial)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Screen Keep-Awake (`kgka_music_hl/screen`)

  private func handleScreenCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "setKeepScreenOn":
      let enabled: Bool
      if let flag = call.arguments as? Bool {
        enabled = flag
      } else if let map = call.arguments as? [String: Any], let flag = map["enabled"] as? Bool {
        enabled = flag
      } else {
        enabled = false
      }
      setKeepScreenOn(enabled)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func setKeepScreenOn(_ enabled: Bool) {
    desiredKeepScreenOn = enabled
    refreshDisplaySleepAssertion()
  }

  func refreshDisplaySleepAssertion() {
    let shouldHold = desiredKeepScreenOn && window?.isKeyWindow == true
      && window?.isVisible == true && window?.isMiniaturized == false
    if shouldHold {
      guard !hasDisplaySleepAssertion else { return }
      let reason = "KA Music 播放页保持屏幕常亮" as CFString
      let status = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        reason,
        &displaySleepAssertionID
      )
      if status == kIOReturnSuccess {
        hasDisplaySleepAssertion = true
      }
    } else if hasDisplaySleepAssertion {
      IOPMAssertionRelease(displaySleepAssertionID)
      displaySleepAssertionID = 0
      hasDisplaySleepAssertion = false
    }
  }

  // MARK: - Status Bar Lyrics (`kgka_music_hl/desktop_lyrics`)

  private func handleDesktopLyricsCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "checkPermission":
      result(true)
    case "requestPermission":
      result(nil)
    case "show":
      if let args = call.arguments as? [String: Any] {
        currentTitle = (args["title"] as? String) ?? ""
        currentArtist = (args["artist"] as? String) ?? ""
      }
      ensureStatusBarLyrics()
      refreshStatusBarDisplay()
      result(nil)
    case "hide":
      removeStatusBarLyrics(notifyFlutter: false)
      result(nil)
    case "updateLyrics":
      if let args = call.arguments as? [String: Any] {
        currentLyric = ((args["current"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      }
      refreshStatusBarDisplay()
      result(nil)
    case "updatePlayState":
      if let args = call.arguments as? [String: Any] {
        isPlaying = (args["isPlaying"] as? Bool) ?? false
      }
      refreshStatusBarDisplay()
      result(nil)
    case "updateKaraokeProgress", "updateSettings", "setAppForeground":
      result(nil)
    case "isVisible":
      result(statusItem != nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func ensureStatusBarLyrics() {
    guard statusItem == nil else { return }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      if #available(macOS 11.0, *) {
        let icon = NSImage(
          systemSymbolName: "music.note",
          accessibilityDescription: "KA Music 状态栏歌词"
        )
        icon?.isTemplate = true
        button.image = icon
        button.imagePosition = .imageLeading
      }
      button.font = NSFont.menuBarFont(ofSize: 12.5)
    }

    let menu = NSMenu()
    let infoItem = NSMenuItem(title: "KA Music", action: nil, keyEquivalent: "")
    infoItem.isEnabled = false
    menu.addItem(infoItem)
    self.songInfoMenuItem = infoItem

    menu.addItem(NSMenuItem.separator())

    let playItem = NSMenuItem(
      title: isPlaying ? "暂停" : "播放",
      action: #selector(onStatusTogglePlay),
      keyEquivalent: ""
    )
    playItem.target = self
    menu.addItem(playItem)
    self.playPauseMenuItem = playItem

    let prevItem = NSMenuItem(
      title: "上一首",
      action: #selector(onStatusPrevious),
      keyEquivalent: ""
    )
    prevItem.target = self
    menu.addItem(prevItem)

    let nextItem = NSMenuItem(
      title: "下一首",
      action: #selector(onStatusNext),
      keyEquivalent: ""
    )
    nextItem.target = self
    menu.addItem(nextItem)

    menu.addItem(NSMenuItem.separator())

    let showWindowItem = NSMenuItem(
      title: "显示 KA Music 主窗口",
      action: #selector(onStatusShowWindow),
      keyEquivalent: ""
    )
    showWindowItem.target = self
    menu.addItem(showWindowItem)

    let hideLyricsItem = NSMenuItem(
      title: "关闭状态栏歌词",
      action: #selector(onStatusHideLyrics),
      keyEquivalent: ""
    )
    hideLyricsItem.target = self
    menu.addItem(hideLyricsItem)

    menu.addItem(NSMenuItem.separator())

    let quitItem = NSMenuItem(
      title: "退出 KA Music",
      action: #selector(onStatusQuit),
      keyEquivalent: ""
    )
    quitItem.target = self
    menu.addItem(quitItem)

    item.menu = menu
    self.statusItem = item
  }

  private func removeStatusBarLyrics(notifyFlutter: Bool) {
    if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
      songInfoMenuItem = nil
      playPauseMenuItem = nil
    }
    if notifyFlutter {
      desktopLyricsChannel?.invokeMethod(
        "onVisibilityChanged",
        arguments: ["visible": false, "userClosed": true]
      )
    }
  }

  private func refreshStatusBarDisplay() {
    guard let item = statusItem else { return }

    let fallbackTrack = currentTitle.isEmpty
      ? "KA Music"
      : (currentArtist.isEmpty ? currentTitle : "\(currentTitle) - \(currentArtist)")

    let displayText: String
    if !currentLyric.isEmpty {
      displayText = truncateMenuBarText(currentLyric, maxUnits: 34)
    } else {
      displayText = truncateMenuBarText(fallbackTrack, maxUnits: 28)
    }

    if let button = item.button {
      button.title = " \(displayText)"
      button.toolTip = fallbackTrack
      if #available(macOS 11.0, *) {
        let symbolName = isPlaying ? "music.note" : "pause.fill"
        let icon = NSImage(
          systemSymbolName: symbolName,
          accessibilityDescription: "KA Music"
        )
        icon?.isTemplate = true
        button.image = icon
      }
    }

    songInfoMenuItem?.title = "♪ \(truncateMenuBarText(fallbackTrack, maxUnits: 44))"
    playPauseMenuItem?.title = isPlaying ? "暂停" : "播放"
  }

  /// 按视觉宽度截断菜单栏歌词（中文/全角按 2 单位，ASCII 按 1 单位），避免挤占 MacBook 刘海区域。
  private func truncateMenuBarText(_ text: String, maxUnits: Int) -> String {
    var units = 0
    var result = ""
    for ch in text {
      let charUnits = ch.unicodeScalars.contains(where: { $0.value > 0x2E7F }) ? 2 : 1
      if units + charUnits > maxUnits {
        return result + "…"
      }
      units += charUnits
      result.append(ch)
    }
    return result
  }

  @objc private func onStatusTogglePlay() {
    dispatchMenuCommand("togglePlay")
  }

  @objc private func onStatusPrevious() {
    dispatchMenuCommand("previous")
  }

  @objc private func onStatusNext() {
    dispatchMenuCommand("next")
  }

  @objc private func onStatusShowWindow() {
    showMainWindow()
  }

  @objc private func onStatusHideLyrics() {
    removeStatusBarLyrics(notifyFlutter: true)
  }

  @objc private func onStatusQuit() {
    NSApp.terminate(nil)
  }

  // MARK: - macOS System Actions (`kgka_music_hl/macos_system`)

  func dispatchMenuCommand(_ command: String) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.menuChannelReady, let channel = self.macosSystemChannel {
        channel.invokeMethod("onMenuCommand", arguments: command)
      } else {
        self.pendingMenuCommands.append(command)
      }
    }
  }

  func showMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    if let win = window {
      if win.isMiniaturized {
        win.deminiaturize(nil)
      }
      win.makeKeyAndOrderFront(nil)
    }
  }

  private func handleMacOSSystemCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "ready":
      menuChannelReady = true
      let queued = pendingMenuCommands
      pendingMenuCommands.removeAll()
      for cmd in queued {
        macosSystemChannel?.invokeMethod("onMenuCommand", arguments: cmd)
      }
      result(nil)
    case "revealInFinder":
      guard let args = call.arguments as? [String: Any],
            let path = args["path"] as? String,
            !path.isEmpty else {
        result(false)
        return
      }
      let fileURL = URL(fileURLWithPath: path)
      if FileManager.default.fileExists(atPath: path) {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        result(true)
      } else {
        let parentURL = fileURL.deletingLastPathComponent()
        result(NSWorkspace.shared.open(parentURL))
      }
    case "startWindowDrag":
      if let win = window, let event = NSApp.currentEvent {
        win.performDrag(with: event)
      }
      result(nil)
    case "toggleWindowZoom":
      window?.zoom(nil)
      result(nil)
    case "showMainWindow":
      showMainWindow()
      result(nil)
    case "pickDirectory":
      let args = call.arguments as? [String: Any]
      let title = args?["title"] as? String
      presentDirectoryPicker(title: title, result: result)
    case "saveFile":
      guard let args = call.arguments as? [String: Any] else {
        result(
          FlutterError(
            code: "INVALID_ARGS",
            message: "Missing saveFile arguments",
            details: nil
          )
        )
        return
      }
      let fileName = args["fileName"] as? String
      let title = args["title"] as? String
      let data: Data?
      if let typed = args["bytes"] as? FlutterStandardTypedData {
        data = typed.data
      } else if let raw = args["bytes"] as? Data {
        data = raw
      } else {
        data = nil
      }
      presentSavePanel(fileName: fileName, title: title, data: data, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func presentDirectoryPicker(title: String?, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.canCreateDirectories = true
      if let title = title, !title.isEmpty {
        panel.message = title
        panel.prompt = "选择"
      }
      let finish: (NSApplication.ModalResponse) -> Void = { response in
        if response == .OK, let url = panel.url {
          result(url.path)
        } else {
          result(nil)
        }
      }
      if let win = self?.window, win.isVisible {
        panel.beginSheetModal(for: win, completionHandler: finish)
      } else {
        finish(panel.runModal())
      }
    }
  }

  private func presentSavePanel(
    fileName: String?,
    title: String?,
    data: Data?,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.main.async { [weak self] in
      let panel = NSSavePanel()
      panel.canCreateDirectories = true
      panel.isExtensionHidden = false
      if let fileName = fileName, !fileName.isEmpty {
        panel.nameFieldStringValue = fileName
      }
      if let title = title, !title.isEmpty {
        panel.message = title
        panel.prompt = "导出"
      }
      let finish: (NSApplication.ModalResponse) -> Void = { response in
        guard response == .OK, let url = panel.url else {
          result(nil)
          return
        }
        if let payload = data {
          do {
            try Self.writeFileAtomically(payload, to: url)
          } catch {
            result(
              FlutterError(
                code: "WRITE_FAILED",
                message: error.localizedDescription,
                details: url.path
              )
            )
            return
          }
        }
        result(url.path)
      }
      if let win = self?.window, win.isVisible {
        panel.beginSheetModal(for: win, completionHandler: finish)
      } else {
        finish(panel.runModal())
      }
    }
  }

  static func writeFileAtomically(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: .atomic)
  }
}
