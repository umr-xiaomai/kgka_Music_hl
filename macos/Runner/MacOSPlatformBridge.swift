import AVFoundation
import Cocoa
import FlutterMacOS
import IOKit.pwr_mgt

/// macOS 原生平台桥接：
/// 1. `kgka_music_hl/deep_link` — `kgka://` URL Scheme 冷启动与运行期转发
/// 2. `kgka_music_hl/screen` — `IOPMAssertion` 播放页阻止显示器休眠
/// 3. `kgka_music_hl/desktop_lyrics` — 系统顶部菜单栏实时歌词与快捷播控 (`NSStatusItem`)
/// 4. `kgka_music_hl/macos_system` — 访达定位、透明顶栏拖拽/缩放及主菜单指令转发
/// 5. `com.hoilai.mm.music/song_recognition` — 听歌识曲的麦克风控制和 PCM 事件流
final class MacOSPlatformBridge: NSObject {
  static let shared = MacOSPlatformBridge()

  private weak var window: NSWindow?
  private var deepLinkChannel: FlutterMethodChannel?
  private var screenChannel: FlutterMethodChannel?
  private var desktopLyricsChannel: FlutterMethodChannel?
  private var macosSystemChannel: FlutterMethodChannel?
  private var songRecognitionChannel: FlutterMethodChannel?
  private var songRecognitionStreamChannel: FlutterEventChannel?
  // 录音器由当前 Flutter 引擎的通道处理器持有，引擎卸载时一并释放。
  private weak var songRecognitionRecorder: SongRecognitionRecorder?

  private var pendingInitialLink: String?
  private var deepLinkReady = false

  private var pendingMenuCommands: [String] = []
  private static let maxPendingMenuCommands = 8
  private var menuChannelReady = false
  private var mouseMonitor: Any?
  private var lastLeftMouseDownEvent: NSEvent?
  private var isFilePanelPresented = false

  // Window live-resize / zoom blur-freeze coordination
  private var isWindowLiveResizing = false
  private var isWindowZooming = false
  private var lastEmittedWindowResizing = false
  private var zoomSettleWorkItem: DispatchWorkItem?
  private var zoomFallbackWorkItem: DispatchWorkItem?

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

    detachSongRecognition()
    let recorder = SongRecognitionRecorder(window: window)
    let recognition = FlutterMethodChannel(
      name: "com.hoilai.mm.music/song_recognition",
      binaryMessenger: messenger
    )
    recognition.setMethodCallHandler(recorder.handle)
    songRecognitionChannel = recognition
    let stream = FlutterEventChannel(
      name: "com.hoilai.mm.music/song_recognition_stream",
      binaryMessenger: messenger
    )
    stream.setStreamHandler(recorder)
    songRecognitionStreamChannel = stream
    songRecognitionRecorder = recorder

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

  func stopSongRecognition() {
    songRecognitionRecorder?.cancelFromWindow()
  }

  private func detachSongRecognition() {
    stopSongRecognition()
    songRecognitionStreamChannel?.setStreamHandler(nil)
    songRecognitionStreamChannel = nil
    songRecognitionChannel?.setMethodCallHandler(nil)
    songRecognitionChannel = nil
    songRecognitionRecorder = nil
  }

  func cleanup() {
    detachSongRecognition()
    resetWindowResizeState(notifyFlutter: false)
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

  // MARK: - Window Resize & Zoom State (`kgka_music_hl/macos_system`)

  func handleWindowWillStartLiveResize() {
    isWindowLiveResizing = true
    emitWindowResizeStateIfNeeded()
  }

  func handleWindowDidEndLiveResize() {
    isWindowLiveResizing = false
    isWindowZooming = false
    cancelWindowZoomTimers()
    emitWindowResizeStateIfNeeded()
  }

  func beginWindowZoom() {
    isWindowZooming = true
    emitWindowResizeStateIfNeeded()
    zoomFallbackWorkItem?.cancel()
    let fallback = DispatchWorkItem { [weak self] in
      self?.finishWindowZoomIfSettled()
    }
    zoomFallbackWorkItem = fallback
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: fallback)
  }

  func handleWindowDidResize() {
    guard isWindowZooming else { return }
    if isWindowLiveResizing || window?.inLiveResize == true {
      return
    }
    zoomFallbackWorkItem?.cancel()
    zoomFallbackWorkItem = nil
    zoomSettleWorkItem?.cancel()
    let settle = DispatchWorkItem { [weak self] in
      self?.finishWindowZoomIfSettled()
    }
    zoomSettleWorkItem = settle
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: settle)
  }

  func resetWindowResizeState(notifyFlutter: Bool) {
    cancelWindowZoomTimers()
    isWindowLiveResizing = false
    isWindowZooming = false
    if notifyFlutter {
      emitWindowResizeStateIfNeeded()
    } else {
      lastEmittedWindowResizing = false
    }
  }

  private func cancelWindowZoomTimers() {
    zoomSettleWorkItem?.cancel()
    zoomSettleWorkItem = nil
    zoomFallbackWorkItem?.cancel()
    zoomFallbackWorkItem = nil
  }

  private func finishWindowZoomIfSettled() {
    if isWindowLiveResizing || window?.inLiveResize == true {
      return
    }
    cancelWindowZoomTimers()
    isWindowZooming = false
    emitWindowResizeStateIfNeeded()
  }

  private func emitWindowResizeStateIfNeeded() {
    let active = isWindowLiveResizing || isWindowZooming
    guard active != lastEmittedWindowResizing else { return }
    lastEmittedWindowResizing = active
    let send: () -> Void = { [weak self] in
      self?.macosSystemChannel?.invokeMethod("onWindowResizeStateChanged", arguments: active)
    }
    if Thread.isMainThread {
      send()
    } else {
      DispatchQueue.main.async(execute: send)
    }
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
      beginWindowZoom()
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

// MARK: - Song Recognition

private final class SongRecognitionRecorder: NSObject, FlutterStreamHandler {
  private enum Event {
    case chunk(Data, Double)
    case error(String)
  }

  private weak var window: NSWindow?
  private var eventSink: FlutterEventSink?
  private var engine: AVAudioEngine?
  private var configurationObserver: NSObjectProtocol?
  private var activeSessionId: String?

  init(window: NSWindow) {
    self.window = window
    super.init()
  }

  deinit {
    stop()
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stop(sessionId: (arguments as? [String: Any])?["sessionId"] as? String)
    eventSink = nil
    return nil
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isSupported":
      result(true)
    case "checkPermission":
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized: result("granted")
      case .notDetermined: result("denied")
      case .denied: result("permanentlyDenied")
      case .restricted: result("restricted")
      @unknown default: result("restricted")
      }
    case "requestPermission":
      AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async {
          if AVCaptureDevice.authorizationStatus(for: .audio) == .restricted {
            result("restricted")
          } else {
            result(granted ? "granted" : "permanentlyDenied")
          }
        }
      }
    case "start":
      start(call.arguments as? [String: Any], result: result)
    case "stop":
      stop(sessionId: (call.arguments as? [String: Any])?["sessionId"] as? String)
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func start(_ arguments: [String: Any]?, result: @escaping FlutterResult) {
    stop()
    let sessionId = arguments?["sessionId"] as? String
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未获得麦克风权限", details: nil))
      return
    }
    // 授权弹窗期间可能已关闭主窗口，避免在后台重新开启麦克风。
    guard window?.isVisible == true else {
      result(FlutterError(code: "INIT_FAILED", message: "听歌识曲窗口已关闭", details: nil))
      return
    }
    let sampleRate = arguments?["sampleRate"] as? Int ?? 8000
    let channels = arguments?["channels"] as? Int ?? 1
    guard sampleRate == 8000, channels == 1,
          let output = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels), interleaved: true
          ) else {
      result(FlutterError(code: "INIT_FAILED", message: "听歌识曲仅支持 8000 Hz 单声道", details: nil))
      return
    }

    let engine = AVAudioEngine()
    let input = engine.inputNode
    let hardware = input.inputFormat(forBus: 0)
    let source = input.outputFormat(forBus: 0)
    guard hardware.sampleRate > 0, hardware.channelCount > 0,
          source.sampleRate > 0, source.channelCount > 0,
          let converter = AVAudioConverter(from: source, to: output) else {
      result(FlutterError(code: "INIT_FAILED", message: "无法初始化麦克风输入", details: nil))
      return
    }
    converter.downmix = true
    converter.dither = false
    converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue

    // 一次录音对应一个引擎。停止或重启后丢弃旧会话排队中的事件。
    let emit: (Event) -> Void = { [weak self, weak engine] event in
      DispatchQueue.main.async { [weak self, weak engine] in
        guard let self, let engine,
              self.engine === engine,
              self.activeSessionId == sessionId else { return }
        switch event {
        case let .chunk(data, rms):
          var payload: [String: Any] = [
            "type": "chunk",
            "pcm": FlutterStandardTypedData(bytes: data),
            "rms": rms,
          ]
          if let sessionId { payload["sessionId"] = sessionId }
          self.eventSink?(payload)
        case let .error(message):
          self.stop(sessionId: sessionId)
          var payload: [String: Any] = [
            "type": "error",
            "code": "READ_FAILED",
            "message": message,
          ]
          if let sessionId { payload["sessionId"] = sessionId }
          self.eventSink?(payload)
        }
      }
    }

    do {
      // 让 tap 沿用输入节点原生格式，转换器仅由本次 tap 持有。
      try Self.installTap(on: input, bufferSize: AVAudioFrameCount(source.sampleRate / 10)) { buffer in
        if let event = Self.convert(buffer, using: converter) {
          emit(event)
        }
      }
      self.engine = engine
      self.activeSessionId = sessionId
      configurationObserver = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
      ) { _ in
        emit(.error("音频设备配置发生变化，录音已中断"))
      }
      try engine.start()
      result(true)
    } catch {
      stop()
      result(FlutterError(code: "INIT_FAILED", message: error.localizedDescription, details: nil))
    }
  }

  private static func installTap(
    on input: AVAudioInputNode, bufferSize: AVAudioFrameCount,
    process: @escaping (AVAudioPCMBuffer) -> Void
  ) throws {
    #if compiler(>=6.4)
    // macOS 27 起可以捕获安装 tap 时发生的设备错误。
    if #available(macOS 27.0, *) {
      try input.installAudioTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, _ in
        process(AVAudioPCMBuffer(copying: buffer))
      }
      return
    }
    #endif
    input.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, _ in
      process(buffer)
    }
  }

  func stop(sessionId: String? = nil) {
    if let sessionId, activeSessionId != sessionId { return }
    if let configurationObserver {
      NotificationCenter.default.removeObserver(configurationObserver)
      self.configurationObserver = nil
    }
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
    activeSessionId = nil
  }

  func cancelFromWindow() {
    guard let sessionId = activeSessionId else {
      stop()
      return
    }
    eventSink?([
      "type": "cancelled",
      "code": "WINDOW_CLOSED",
      "message": "识曲窗口已关闭",
      "sessionId": sessionId,
    ])
    stop(sessionId: sessionId)
  }

  private static func convert(_ input: AVAudioPCMBuffer, using converter: AVAudioConverter) -> Event? {
    guard input.frameLength > 0 else { return nil }
    guard input.format == converter.inputFormat else { return .error("麦克风输入格式已改变") }
    let format = converter.outputFormat
    let frames = ceil(Double(input.frameLength) * format.sampleRate / input.format.sampleRate)
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
      return .error("无法分配音频转换缓冲区")
    }

    var data = Data()
    var sumSquares = 0.0
    var consumed = false
    // 短帧可能先读到转换器缓存的上一批输出。每个输入缓冲区只提交一次。
    repeat {
      var error: NSError?
      let status = converter.convert(to: output, error: &error) { _, inputStatus in
        if consumed {
          inputStatus.pointee = .noDataNow
          return nil
        }
        consumed = true
        inputStatus.pointee = .haveData
        return input
      }
      guard status == .haveData || status == .inputRanDry,
            consumed || output.frameLength > 0,
            let samples = output.int16ChannelData?.pointee else {
        return .error(error?.localizedDescription ?? "麦克风音频转换失败")
      }
      let pcm = UnsafeBufferPointer(start: samples, count: Int(output.frameLength))
      // macOS 的原生 Int16 为有符号小端序，直接复制有效帧，不附加文件头。
      data.append(pcm)
      for sample in pcm {
        let value = Double(sample)
        sumSquares += value * value
      }
    } while !consumed

    let count = data.count / MemoryLayout<Int16>.size
    guard count > 0 else { return nil }
    let rms = sqrt(sumSquares / Double(count)) / 32768.0
    return .chunk(data, min(1.0, rms * 4.0))
  }
}
