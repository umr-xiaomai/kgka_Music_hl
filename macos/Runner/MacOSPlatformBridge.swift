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
  private static let maxPendingMenuCommands = 8
  private var menuChannelReady = false
  private var mouseMonitor: Any?
  private var lastLeftMouseDownEvent: NSEvent?
  private var isFilePanelPresented = false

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
  private var lastButtonTitle: String?
  private var lastButtonToolTip: String?
  private var lastButtonPlayingIcon: Bool?
  private var lastSongInfoTrack: String?
  private var lastPlayPausePlaying: Bool?
  private static let whitespaceRegex = try? NSRegularExpression(pattern: "\\s+")
  private lazy var playingSymbolImage: NSImage? = {
    if #available(macOS 11.0, *) {
      let icon = NSImage(
        systemSymbolName: "music.note",
        accessibilityDescription: "KA Music"
      )
      icon?.isTemplate = true
      return icon
    }
    return nil
  }()
  private lazy var pausedSymbolImage: NSImage? = {
    if #available(macOS 11.0, *) {
      let icon = NSImage(
        systemSymbolName: "pause.fill",
        accessibilityDescription: "KA Music"
      )
      icon?.isTemplate = true
      return icon
    }
    return nil
  }()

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

    if mouseMonitor == nil {
      mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
        if event.type == .leftMouseDown {
          self?.lastLeftMouseDownEvent = event
        } else if event.type == .leftMouseUp {
          self?.lastLeftMouseDownEvent = nil
        }
        return event
      }
    }
  }

  func cleanup() {
    if let monitor = mouseMonitor {
      NSEvent.removeMonitor(monitor)
      mouseMonitor = nil
    }
    lastLeftMouseDownEvent = nil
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
        let nextTitle = normalizeMenuBarText((args["title"] as? String) ?? "")
        let nextArtist = normalizeMenuBarText((args["artist"] as? String) ?? "")
        if nextTitle != currentTitle || nextArtist != currentArtist {
          currentLyric = ""
        }
        currentTitle = nextTitle
        currentArtist = nextArtist
      }
      ensureStatusBarLyrics()
      refreshStatusBarDisplay()
      result(nil)
    case "hide":
      removeStatusBarLyrics(notifyFlutter: false)
      result(nil)
    case "updateLyrics":
      if let args = call.arguments as? [String: Any] {
        currentLyric = normalizeMenuBarText((args["current"] as? String) ?? "")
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
      lastButtonTitle = nil
      lastButtonToolTip = nil
      lastButtonPlayingIcon = nil
      lastSongInfoTrack = nil
      lastPlayPausePlaying = nil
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

    let hasTrack = !currentTitle.isEmpty
    let fallbackTrack = !hasTrack
      ? "KA Music"
      : (currentArtist.isEmpty ? currentTitle : "\(currentTitle) - \(currentArtist)")

    let barFont = item.button?.font ?? NSFont.menuBarFont(ofSize: 12.5)

    let displayText: String
    if !currentLyric.isEmpty {
      displayText = truncateMenuBarText(currentLyric, maxWidth: 220, font: barFont)
    } else if hasTrack {
      displayText = truncateMenuBarText(fallbackTrack, maxWidth: 185, font: barFont)
    } else {
      displayText = "KA Music"
    }

    if let button = item.button {
      let nextTitle = " \(displayText)"
      if lastButtonTitle != nextTitle {
        button.title = nextTitle
        lastButtonTitle = nextTitle
      }
      let nextToolTip = hasTrack ? fallbackTrack : "KA Music · 暂无播放曲目"
      if lastButtonToolTip != nextToolTip {
        button.toolTip = nextToolTip
        lastButtonToolTip = nextToolTip
      }
      if #available(macOS 11.0, *), lastButtonPlayingIcon != isPlaying {
        button.image = isPlaying ? playingSymbolImage : pausedSymbolImage
        lastButtonPlayingIcon = isPlaying
      }
    }

    let trackMenuKey = hasTrack ? fallbackTrack : ""
    if lastSongInfoTrack != trackMenuKey {
      lastSongInfoTrack = trackMenuKey
      let menuFont = NSFont.menuFont(ofSize: 0)
      songInfoMenuItem?.title = hasTrack
        ? "♪ \(truncateMenuBarText(fallbackTrack, maxWidth: 280, font: menuFont))"
        : "♪ 暂无播放曲目"
    }
    if lastPlayPausePlaying != isPlaying {
      lastPlayPausePlaying = isPlaying
      playPauseMenuItem?.title = isPlaying ? "暂停" : "播放"
    }
  }

  /// 折叠歌词/标题内部换行、制表符和连续空白，避免菜单栏出现错位或空白截断。
  private func normalizeMenuBarText(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    guard let regex = Self.whitespaceRegex else { return trimmed }
    let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
    return regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: " ")
  }

  /// 基于菜单栏实际字体测量像素宽度截断文本，避免挤占 MacBook 刘海区域。
  private func truncateMenuBarText(_ text: String, maxWidth: CGFloat, font: NSFont) -> String {
    let attrs: [NSAttributedString.Key: Any] = [.font: font]
    if (text as NSString).size(withAttributes: attrs).width <= maxWidth {
      return text
    }
    let ellipsis = "…"
    let ellipsisWidth = (ellipsis as NSString).size(withAttributes: attrs).width
    let budget = max(0, maxWidth - ellipsisWidth)
    let chars = Array(text)
    var low = 0
    var high = chars.count
    while low < high {
      let mid = (low + high + 1) / 2
      let candidate = String(chars[0..<mid])
      if (candidate as NSString).size(withAttributes: attrs).width <= budget {
        low = mid
      } else {
        high = mid - 1
      }
    }
    let prefix = String(chars[0..<low]).trimmingCharacters(in: .whitespaces)
    return prefix.isEmpty ? ellipsis : prefix + ellipsis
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
        // 避免冷启动就绪前重复点击造成无界积压和重放风暴。
        if self.pendingMenuCommands.last != command {
          self.pendingMenuCommands.append(command)
          if self.pendingMenuCommands.count > Self.maxPendingMenuCommands {
            self.pendingMenuCommands.removeFirst(
              self.pendingMenuCommands.count - Self.maxPendingMenuCommands
            )
          }
        }
      }
    }
  }

  func showMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    if let win = window {
      (win as? MainFlutterWindow)?.cancelPendingHideAfterFullScreen()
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
      DispatchQueue.global(qos: .userInitiated).async {
        let exists = FileManager.default.fileExists(atPath: path)
        DispatchQueue.main.async {
          if exists {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            result(true)
          } else {
            let parentURL = fileURL.deletingLastPathComponent()
            result(NSWorkspace.shared.open(parentURL))
          }
        }
      }
    case "startWindowDrag":
      let leftPressed = (NSEvent.pressedMouseButtons & 1) != 0
      let candidateEvent =
        (NSApp.currentEvent?.type == .leftMouseDown ? NSApp.currentEvent : nil)
        ?? lastLeftMouseDownEvent
      if leftPressed,
         let win = window,
         let event = candidateEvent,
         event.type == .leftMouseDown,
         event.window === win {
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
      let data: Data
      if let typed = args["bytes"] as? FlutterStandardTypedData {
        data = typed.data
      } else if let raw = args["bytes"] as? Data {
        data = raw
      } else {
        result(
          FlutterError(
            code: "INVALID_ARGS",
            message: "Missing or invalid bytes argument",
            details: nil
          )
        )
        return
      }
      presentSavePanel(fileName: fileName, title: title, data: data, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func presentDirectoryPicker(title: String?, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      if self.isFilePanelPresented {
        result(nil)
        return
      }
      self.isFilePanelPresented = true
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.canCreateDirectories = true
      if let title = title, !title.isEmpty {
        panel.message = title
        panel.prompt = "选择"
      }
      let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
        self?.isFilePanelPresented = false
        if response == .OK, let url = panel.url {
          result(url.path)
        } else {
          result(nil)
        }
      }
      if let win = self.window, win.isVisible {
        panel.beginSheetModal(for: win, completionHandler: finish)
      } else {
        finish(panel.runModal())
      }
    }
  }

  private func presentSavePanel(
    fileName: String?,
    title: String?,
    data: Data,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      if self.isFilePanelPresented {
        result(nil)
        return
      }
      self.isFilePanelPresented = true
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
      let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
        self?.isFilePanelPresented = false
        guard response == .OK, let url = panel.url else {
          result(nil)
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            try Self.writeFileAtomically(data, to: url)
            DispatchQueue.main.async {
              result(url.path)
            }
          } catch {
            DispatchQueue.main.async {
              result(
                FlutterError(
                  code: "WRITE_FAILED",
                  message: error.localizedDescription,
                  details: url.path
                )
              )
            }
          }
        }
      }
      if let win = self.window, win.isVisible {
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
