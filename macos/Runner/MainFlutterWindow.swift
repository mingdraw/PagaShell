import CFNetwork
import Cocoa
import FlutterMacOS
import Darwin
import QuartzCore
import Security
import SystemConfiguration

private final class MacClipboardOffer: NSObject, NSPasteboardItemDataProvider {
  static let marker = NSPasteboard.PasteboardType("com.pagashell.remote-clipboard")

  let id: String
  let type: NSPasteboard.PasteboardType
  private let fileCount: Int
  private var fileIndices: [ObjectIdentifier: Int] = [:]
  private weak var channel: FlutterMethodChannel?
  private var valid = true
  private var requested = false
  private var finished = false
  private var serving = false
  private var data: [String: Any]?
  private var retryBoard: NSPasteboard?

  init(id: String, fileCount: Int, channel: FlutterMethodChannel) {
    self.id = id
    self.fileCount = fileCount
    self.type = fileCount == 0 ? .string : .fileURL
    self.channel = channel
  }

  func makeItems() -> [NSPasteboardItem] {
    (0..<max(1, fileCount)).map { index in
      let item = NSPasteboardItem()
      if index == 0 {
        item.setString(id, forType: Self.marker)
      }
      if fileCount > 0 {
        fileIndices[ObjectIdentifier(item)] = index
      }
      item.setDataProvider(self, forTypes: [type])
      return item
    }
  }

  func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
    valid = false
    retryBoard = nil
  }

  private func value(at index: Int, in data: [String: Any]) -> String? {
    if type == .string {
      return data["text"] as? String
    }
    guard let paths = data["files"] as? [String], paths.count == fileCount,
          (paths[index] as NSString).isAbsolutePath else { return nil }
    return URL(fileURLWithPath: paths[index]).absoluteString
  }

  private func materialized(_ reply: Any?) {
    data = reply as? [String: Any]
    finished = true
    guard let board = retryBoard, let data else { return }
    retryBoard = nil
    // AppKit doesn't call a provider again after it returned without data.
    // Replace an offer which was already read, if the user has not copied
    // anything else while the transfer finished in the background.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.valid, board.string(forType: Self.marker) == self.id else { return }
      let values = (0..<max(1, self.fileCount)).compactMap { self.value(at: $0, in: data) }
      guard values.count == max(1, self.fileCount) else { return }
      let items = values.enumerated().map { index, value in
        let item = NSPasteboardItem()
        if index == 0 { item.setString(self.id, forType: Self.marker) }
        item.setString(value, forType: self.type)
        return item
      }
      board.clearContents()
      _ = board.writeObjects(items)
    }
  }

  func pasteboard(
    _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
    provideDataForType type: NSPasteboard.PasteboardType
  ) {
    // The offer is owned by the platform thread. Keep its run loop servicing
    // Flutter replies while the system pasteboard waits for this format.
    guard valid, !serving, type == self.type, let channel else { return }
    if retryBoard != nil && !finished { return }
    serving = true
    defer { serving = false }
    if !requested {
      requested = true
      channel.invokeMethod("materialize", arguments: id) { [weak self] reply in
        self?.materialized(reply)
      }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 4
    while valid, !finished, ProcessInfo.processInfo.systemUptime < deadline {
      _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }
    guard valid else { return }
    if !finished {
      retryBoard = pasteboard
    } else if let data,
              let index = (type == .string ? 0 : fileIndices[ObjectIdentifier(item)]),
              let value = value(at: index, in: data) {
      item.setString(value, forType: type)
    }
  }
}

// NSVisualEffectView 的系统材质不能指定半径，并且会改变窗口底色。
// 仅在当前系统提供这些非公开符号时启用可调模糊，缺失时保留普通透景。
enum MacWindowBlur {
  // 全透明底色可能让首次开启的背景模糊越过系统圆角。保留微小的非零
  // alpha 以使用窗口轮廓裁剪，在 8 位和 16 位颜色通道中仍会舍入为 0。
  static let backgroundColor = NSColor(white: 0, alpha: 0.000_001)

  private typealias MainConnection = @convention(c) () -> Int32
  private typealias SetRadius = @convention(c) (Int32, CGWindowID, Int32) -> Int32

  static let apply: ((CGWindowID, Int32) -> Bool)? = {
    guard let process = dlopen(nil, RTLD_LAZY) else { return nil }
    defer { dlclose(process) }
    guard let connection = dlsym(process, "CGSMainConnectionID"),
          let setter = dlsym(process, "CGSSetWindowBackgroundBlurRadius") else { return nil }
    let mainConnection = unsafeBitCast(connection, to: MainConnection.self)
    let setRadius = unsafeBitCast(setter, to: SetRadius.self)
    return { window, radius in setRadius(mainConnection(), window, radius) == 0 }
  }()
}

class MainFlutterWindow: NSWindow {
  private var customTitleBarLayout: (height: CGFloat, buttonCenterFromTop: CGFloat)?
  private var windowChannel: FlutterMethodChannel?
  private var fontsChannel: FlutterMethodChannel?
  private var filesChannel: FlutterMethodChannel?
  private var clipboardChannel: FlutterMethodChannel?
  private var clipboardOffer: MacClipboardOffer?
  private var systemProxyChannel: FlutterMethodChannel?
  private var trayChannel: FlutterMethodChannel?
  private var rdpTextures: MacRdpTextureRegistry?
  private let systemProxy = MacSystemProxy()
  private var systemTray: MacSystemTray?
  private var headerMouseDownEvent: NSEvent?
  private var launchOverlay: MacLaunchOverlayView?
  private var launchRevealFallback: DispatchWorkItem?
  private var glassBacking: (window: NSColor?, flutter: NSColor?, opaque: Bool)?
  private var contentRevealed = false
  private(set) var isHiddenInTray = false
  private(set) var exitingToDaemon = false

  deinit {
    NotificationCenter.default.removeObserver(
      self, name: NSWindow.didResizeNotification, object: self
    )
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let launchColor = MacLaunchOverlayView.canvasColor
    self.backgroundColor = launchColor
    flutterViewController.backgroundColor = launchColor
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)
    rdpTextures = MacRdpTextureRegistry(controller: flutterViewController)

    super.awakeFromNib()
    installLaunchOverlay()

    let fonts = FlutterMethodChannel(
      name: "pagashell/fonts",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    fontsChannel = fonts
    fonts.setMethodCallHandler { call, result in
      guard call.method == "listSystemFonts" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
      let families = Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName })
      result(families.sorted())
    }

    let proxy = FlutterMethodChannel(
      name: "pagashell/system_proxy",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    systemProxyChannel = proxy
    proxy.setMethodCallHandler { [weak self] call, result in
      self?.systemProxy.handle(call, result: result)
    }

    let clipboard = FlutterMethodChannel(
      name: "pagashell/clipboard",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    clipboardChannel = clipboard
    clipboard.setMethodCallHandler { [weak self, weak clipboard] call, result in
      guard let self, let clipboard else { result(nil); return }
      let pasteboard = NSPasteboard.general
      let args = call.arguments as? [String: Any] ?? [:]
      let deferredId = pasteboard.string(forType: MacClipboardOffer.marker)
      let change = deferredId.map { "remote:\($0)" } ?? String(pasteboard.changeCount)
      if call.method == "read" {
        if args["afterChangeId"] as? String == change {
          result(nil)
          return
        }
        // Polling our own lazy offer must never fetch it or echo it to a peer.
        if deferredId != nil {
          result(["changeId": change, "text": NSNull(), "files": [String](), "remoteOffer": true])
          return
        }
        let urls = pasteboard.readObjects(
          forClasses: [NSURL.self],
          options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        let paths = urls.filter { $0.isFileURL }.map { $0.path }
        guard paths.count <= 4096 else {
          result(FlutterError(code: "clipboard_limit", message: "Too many clipboard files", details: nil))
          return
        }
        let text = paths.isEmpty ? pasteboard.string(forType: .string) : nil
        guard (text?.utf8.count ?? 0) <= 16 * 1024 * 1024 else {
          result(FlutterError(code: "clipboard_limit", message: "Clipboard text too large", details: nil))
          return
        }
        result(["changeId": change, "text": text as Any? ?? NSNull(), "files": paths])
        return
      }
      if call.method == "offer" {
        guard args["expectedChangeId"] as? String == change else { result(nil); return }
        guard let id = args["id"] as? String, let fileCount = args["fileCount"] as? Int,
              (0...4096).contains(fileCount) else {
          result(FlutterError(code: "clipboard_invalid", message: "Invalid clipboard offer", details: nil))
          return
        }
        let offer = MacClipboardOffer(id: id, fileCount: fileCount, channel: clipboard)
        let items = offer.makeItems()
        pasteboard.clearContents()
        guard pasteboard.writeObjects(items) else {
          result(FlutterError(code: "clipboard_write", message: "Clipboard write failed", details: nil))
          return
        }
        self.clipboardOffer = offer
        result("remote:\(id)")
        return
      }
      if call.method == "write" {
        guard args["expectedChangeId"] as? String == change else {
          result(nil)
          return
        }
        let paths = args["files"] as? [String] ?? []
        let text = args["text"] as? String
        guard paths.count <= 4096, (text?.utf8.count ?? 0) <= 16 * 1024 * 1024,
              paths.allSatisfy({ ($0 as NSString).isAbsolutePath }) else {
          result(FlutterError(code: "clipboard_invalid", message: "Invalid clipboard content", details: nil))
          return
        }
        pasteboard.clearContents()
        self.clipboardOffer = nil
        var ok = true
        if !paths.isEmpty {
          ok = pasteboard.writeObjects(paths.map { NSURL(fileURLWithPath: $0) })
        } else if let text = text {
          ok = pasteboard.setString(text, forType: .string)
        }
        if ok {
          result(String(pasteboard.changeCount))
        } else {
          result(FlutterError(code: "clipboard_write", message: "Clipboard write failed", details: nil))
        }
        return
      }
      result(FlutterMethodNotImplemented)
    }

    let files = FlutterMethodChannel(
      name: "pagashell/files",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    filesChannel = files
    files.setMethodCallHandler { call, result in
      guard call.method == "getUserHomeDirectory" else {
        result(FlutterMethodNotImplemented)
        return
      }
      // NSHomeDirectory/HOME 在 App Sandbox 中指向容器。账号记录保留真实主目录。
      guard let account = getpwuid(getuid()), let home = account.pointee.pw_dir else {
        result(FlutterError(code: "home_unavailable", message: "User home directory unavailable", details: nil))
        return
      }
      result(String(cString: home))
    }

    let channel = FlutterMethodChannel(
      name: "pagashell/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    windowChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "getWindowButtonCenters" {
        result(self?.windowButtonCentersFromTop() ?? [])
        return
      }
      if call.method == "startWindowDrag" {
        self?.startWindowDrag()
        result(nil)
        return
      }
      if call.method == "setGlassStyle" {
        guard let enabled = call.arguments as? Bool else {
          result(FlutterError(code: "invalid_glass_style", message: "Expected a boolean", details: nil))
          return
        }
        result(self?.setGlassStyle(enabled) ?? false)
        return
      }
      if call.method == "setGlassBlur" {
        guard let radius = call.arguments as? Int, (0...40).contains(radius) else {
          result(FlutterError(code: "invalid_glass_blur", message: "Expected a radius from 0 to 40", details: nil))
          return
        }
        result(self?.setGlassBlur(Int32(radius)) ?? false)
        return
      }
      if call.method == "showWindow" {
        self?.showWindowFromTray()
        result(nil)
        return
      }
      if call.method == "hideWindow" {
        self?.hideWindowToTray()
        result(nil)
        return
      }
      if call.method == "exitUiToTray" {
        self?.exitUiToTray()
        result(nil)
        return
      }
      if call.method == "revealContent" {
        self?.revealContent()
        result(nil)
        return
      }
      if call.method == "destroyWindow" {
        self?.destroyWindowForExit()
        result(nil)
        return
      }
      guard call.method == "setTitleBarHeight" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let arguments = call.arguments as? [String: Any],
            let height = arguments["height"] as? Double,
            height.isFinite, height > 0 else {
        result(FlutterError(code: "invalid_height", message: "Invalid title bar height", details: nil))
        return
      }
      let buttonCenter = arguments["buttonCenterFromTop"] as? Double ?? height / 2
      guard buttonCenter.isFinite, buttonCenter > 0, buttonCenter < height else {
        result(FlutterError(code: "invalid_button_center", message: "Invalid window button center", details: nil))
        return
      }
      self?.setTitleBarHeight(CGFloat(height), buttonCenterFromTop: CGFloat(buttonCenter))
      result(nil)
    }

    let tray = FlutterMethodChannel(
      name: "pagashell/tray",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    trayChannel = tray
    let trayManager = MacSystemTray(channel: tray)
    systemTray = trayManager
    tray.setMethodCallHandler { [weak trayManager] call, result in
      trayManager?.handle(call, result: result)
    }
  }

  override func update() {
    // AppKit 在缩放、窗口激活及退出全屏时会重新布局原生标题栏。
    centerWindowButtons()
    super.update()
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .leftMouseDown {
      headerMouseDownEvent = nil
      if isCustomHeaderContent(event.locationInWindow) {
        headerMouseDownEvent = event
      }
    }
    defer {
      if event.type == .leftMouseUp {
        headerMouseDownEvent = nil
      }
    }
    super.sendEvent(event)
  }

  override func resignKey() {
    headerMouseDownEvent = nil
    super.resignKey()
  }

  @IBAction func showSettings(_ sender: Any?) {
    invokeWindowCommand("showSettings")
  }

  @IBAction func showQuickConnect(_ sender: Any?) {
    invokeWindowCommand("showQuickConnect")
  }

  @IBAction func newService(_ sender: Any?) {
    invokeWindowCommand("newService")
  }

  @IBAction func closeActiveTab(_ sender: Any?) {
    invokeWindowCommand("closeActiveTab")
  }

  private func invokeWindowCommand(_ method: String) {
    if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
    windowChannel?.invokeMethod(method, arguments: nil)
  }

  func startWindowDrag() {
    guard let event = headerMouseDownEvent else { return }
    // performDrag 是应用显式拖窗，不需要重新打开标题栏的自动拖窗。
    headerMouseDownEvent = nil
    performDrag(with: event)
  }

  private func setGlassStyle(_ enabled: Bool) -> Bool {
    guard let controller = contentViewController as? FlutterViewController else { return false }
    // 窗口和 Flutter 视图分别绘制底色。保留动态 NSColor，关闭时仍能跟随系统外观。
    if enabled {
      if glassBacking == nil {
        glassBacking = (backgroundColor, controller.backgroundColor, isOpaque)
      }
      isOpaque = false
      backgroundColor = MacWindowBlur.backgroundColor
      controller.backgroundColor = .clear
    } else if let previous = glassBacking {
      _ = setGlassBlur(0)
      backgroundColor = previous.window
      controller.backgroundColor = previous.flutter
      isOpaque = previous.opaque
      glassBacking = nil
    }
    return enabled
  }

  private func setGlassBlur(_ radius: Int32) -> Bool {
    guard glassBacking != nil, let id = CGWindowID(exactly: windowNumber), id != 0,
          let apply = MacWindowBlur.apply else { return false }
    return apply(id, radius)
  }

  func showWindowFromTray() {
    isHiddenInTray = false
    NSApp.setActivationPolicy(.regular)
    if isMiniaturized {
      deminiaturize(nil)
    }
    NSApp.activate(ignoringOtherApps: true)
    makeKeyAndOrderFront(nil)
    orderFrontRegardless()
  }

  func hideWindowToTray() {
    revealContent()
    isHiddenInTray = true
    orderOut(nil)
    NSApp.setActivationPolicy(.accessory)
  }

  func exitUiToTray() {
    launchRevealFallback?.cancel()
    launchRevealFallback = nil
    exitingToDaemon = true
    isHiddenInTray = false
    orderOut(nil)
    DispatchQueue.main.async {
      NSApp.terminate(nil)
    }
  }

  func destroyWindowForExit() {
    launchRevealFallback?.cancel()
    launchRevealFallback = nil
    isHiddenInTray = false
    NSApp.setActivationPolicy(.regular)
    cleanupTray()
    DispatchQueue.main.async {
      NSApp.terminate(nil)
    }
  }

  private func installLaunchOverlay() {
    guard launchOverlay == nil, let contentView else { return }
    let overlay = MacLaunchOverlayView(frame: contentView.bounds)
    overlay.autoresizingMask = [.width, .height]
    contentView.addSubview(overlay, positioned: .above, relativeTo: nil)
    launchOverlay = overlay
    let fallback = DispatchWorkItem { [weak self] in
      self?.revealContent()
    }
    launchRevealFallback = fallback
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: fallback)
  }

  func revealContent() {
    launchRevealFallback?.cancel()
    launchRevealFallback = nil
    guard !contentRevealed else { return }
    contentRevealed = true
    guard let overlay = launchOverlay else { return }
    launchOverlay = nil
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.06
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      overlay.animator().alphaValue = 0
    }, completionHandler: { [weak overlay] in
      overlay?.removeFromSuperview()
    })
  }

  func reopenFromDock() {
    showWindowFromTray()
    windowChannel?.invokeMethod("windowReopened", arguments: nil)
  }

  func cleanupTray() {
    isHiddenInTray = false
    systemTray?.dispose()
  }

  func cleanupRdpTextures() {
    rdpTextures?.close()
    rdpTextures = nil
  }

  private func isCustomHeaderContent(_ point: NSPoint) -> Bool {
    guard let layout = customTitleBarLayout,
          styleMask.contains(.fullSizeContentView),
          !styleMask.contains(.fullScreen),
          let contentView = contentView else { return false }
    let contentPoint = contentView.convert(point, from: nil)
    let distanceFromTop = contentView.isFlipped
      ? contentPoint.y - contentView.bounds.minY
      : contentView.bounds.maxY - contentPoint.y
    guard contentView.bounds.contains(contentPoint),
          distanceFromTop >= 0, distanceFromTop < layout.height else { return false }
    return ![NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].contains { type in
      guard let button = standardWindowButton(type) else { return false }
      return button.bounds.contains(button.convert(point, from: nil))
    }
  }

  func setTitleBarHeight(_ height: CGFloat, buttonCenterFromTop: CGFloat) {
    if customTitleBarLayout == nil {
      NotificationCenter.default.addObserver(
        self, selector: #selector(refreshTitleBarAfterResize(_:)),
        name: NSWindow.didResizeNotification, object: self
      )
    }
    customTitleBarLayout = (height, buttonCenterFromTop)
    // 保留原生窗口按钮，将隐藏标题栏的拖动交给 Flutter 的空白区域。
    isMovable = false
    centerWindowButtons()
  }

  @objc private func refreshTitleBarAfterResize(_ notification: Notification) {
    // 等当前的窗口缩放完成布局，再恢复 AppKit 重置过的按钮位置。
    DispatchQueue.main.async { [weak self] in
      self?.layoutIfNeeded()
      self?.centerWindowButtons()
    }
  }

  private func windowButtonCentersFromTop() -> [Double] {
    guard let contentView = contentView else { return [] }
    return [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
      guard let button = standardWindowButton(type) else { return nil }
      let center = contentView.convert(
        NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button
      )
      return Double(contentView.isFlipped ? center.y : contentView.bounds.maxY - center.y)
    }
  }

  private func centerWindowButtons() {
    guard let layout = customTitleBarLayout,
          styleMask.contains(.fullSizeContentView),
          !styleMask.contains(.fullScreen),
          let closeButton = standardWindowButton(.closeButton),
          let buttonContainer = closeButton.superview,
          let titleBarContainer = buttonContainer.superview,
          let frameView = titleBarContainer.superview else {
      return
    }

    let height = layout.height
    // 扩展原生按钮的布局；窗口拖动由 Flutter 空白区域显式发起。
    var titleBarFrame = titleBarContainer.frame
    titleBarFrame.size.height = height
    titleBarFrame.origin.y = frameView.isFlipped
      ? frameView.bounds.minY
      : frameView.bounds.maxY - height
    if titleBarContainer.frame != titleBarFrame {
      titleBarContainer.frame = titleBarFrame
    }

    var buttonContainerFrame = buttonContainer.frame
    buttonContainerFrame.origin.y = 0
    buttonContainerFrame.size.height = height
    if buttonContainer.frame != buttonContainerFrame {
      buttonContainer.frame = buttonContainerFrame
    }

    let buttonCenterY = buttonContainer.isFlipped
      ? buttonContainer.bounds.minY + layout.buttonCenterFromTop
      : buttonContainer.bounds.maxY - layout.buttonCenterFromTop
    for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      guard let button = standardWindowButton(type) else { continue }
      var buttonFrame = button.frame
      buttonFrame.origin.y = buttonCenterY - buttonFrame.height / 2
      if button.frame != buttonFrame {
        button.frame = buttonFrame
      }
    }
  }
}

private final class MacSystemProxy {
  private let queue = DispatchQueue(label: "pagashell.system-proxy")
  private let settings = MacProxyPreferences()

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "resolve" {
      guard let args = call.arguments as? [String: Any],
            let rawUrl = args["url"] as? String,
            let url = URL(string: rawUrl) else {
        result(FlutterError(code: "proxy_failed", message: "Invalid proxy lookup request", details: nil))
        return
      }
      queue.async {
        let resolved = self.resolve(url: url)
        DispatchQueue.main.async { result(resolved) }
      }
      return
    }
    if call.method == "inspectUpstream" || call.method == "verifyReleased" {
      guard let args = call.arguments as? [String: Any] else {
        result(FlutterError(code: "proxy_failed", message: "Invalid proxy request", details: nil))
        return
      }
      queue.async {
        do {
          let ports = ["HTTP": args["httpPort"] as? Int ?? 0,
                       "HTTPS": args["httpsPort"] as? Int ?? 0,
                       "SOCKS": args["socksPort"] as? Int ?? 0]
          guard ports.values.allSatisfy({ (0...65535).contains($0) }), ports.values.contains(where: { $0 > 0 }) else {
            throw MacProxyPreferences.Failure.unavailable
          }
          if call.method == "verifyReleased" {
            let released = try self.settings.verifyReleased(ports: Set(ports.values.filter { $0 > 0 }))
            DispatchQueue.main.async { result(released) }
            return
          }
          let chainExisting = args["chainExisting"] as? Bool ?? false
          let upstream = try self.settings.inspectUpstream(ports: ports, chainExisting: chainExisting)
          DispatchQueue.main.async { result(upstream) }
        } catch {
          DispatchQueue.main.async { result(self.flutterError(for: error)) }
        }
      }
      return
    }
    guard let args = call.arguments as? [String: Any], let id = args["owner"] as? String,
          call.method == "enable" || call.method == "restore" else {
      result(FlutterMethodNotImplemented)
      return
    }
    queue.async {
      do {
        if call.method == "enable" {
          let ports = ["HTTP": args["httpPort"] as? Int ?? 0,
                       "HTTPS": args["httpsPort"] as? Int ?? 0,
                       "SOCKS": args["socksPort"] as? Int ?? 0]
          guard ports.values.allSatisfy({ (0...65535).contains($0) }), ports.values.contains(where: { $0 > 0 }) else {
            throw MacProxyPreferences.Failure.unavailable
          }
          let chainExisting = args["chainExisting"] as? Bool ?? false
          let upstream = try self.settings.enable(id, ports: ports, chainExisting: chainExisting)
          DispatchQueue.main.async { result(upstream) }
        } else {
          try self.settings.restore(id)
          DispatchQueue.main.async { result(nil) }
        }
      } catch {
        DispatchQueue.main.async { result(self.flutterError(for: error)) }
      }
    }
  }

  private func flutterError(for error: Error) -> FlutterError {
    let code = MacProxyPreferences.errorCode(for: error)
    // Never return PAC URLs, credentials or the contents of a proxy snapshot.
    return FlutterError(code: code, message: "System proxy operation failed", details: nil)
  }

  private func resolve(url: URL) -> [String: Any]? {
    guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
          let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]] else {
      return nil
    }
    for proxy in proxies {
      guard let type = proxy[kCFProxyTypeKey as String] as? String else { continue }
      if type == (kCFProxyTypeNone as String) { return nil }
      if type == (kCFProxyTypeAutoConfigurationURL as String),
         let pacURL = proxy[kCFProxyAutoConfigurationURLKey as String] as? URL,
         let pacProxy = resolvePAC(url: url, pacURL: pacURL) {
        return pacProxy
      }
      if let mapped = mapProxyEntry(proxy, type: type) { return mapped }
    }
    return nil
  }

  private func mapProxyEntry(_ proxy: [String: Any], type: String) -> [String: Any]? {
    let protocolName: String
    if type == (kCFProxyTypeHTTP as String) || type == (kCFProxyTypeHTTPS as String) {
      // macOS Secure Web Proxy (HTTPS) is an HTTP CONNECT proxy for https:// targets.
      protocolName = "http"
    } else if type == (kCFProxyTypeSOCKS as String) {
      protocolName = "socks5"
    } else {
      return nil
    }
    guard let host = proxy[kCFProxyHostNameKey as String] as? String,
          !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let port = proxy[kCFProxyPortNumberKey as String] as? Int,
          (1...65535).contains(port) else {
      return nil
    }
    return ["protocol": protocolName, "host": host, "port": port]
  }

  private final class PacBox {
    var proxies: [[String: Any]]?
    let runLoop: CFRunLoop
    init(runLoop: CFRunLoop) { self.runLoop = runLoop }
  }

  private func resolvePAC(url: URL, pacURL: URL) -> [String: Any]? {
    let runLoop = CFRunLoopGetCurrent()!
    let box = PacBox(runLoop: runLoop)
    let boxPtr = Unmanaged.passRetained(box).toOpaque()
    var context = CFStreamClientContext(
      version: 0,
      info: boxPtr,
      retain: { info in
        guard let info = info else { return nil }
        _ = Unmanaged<PacBox>.fromOpaque(info).retain()
        return info
      },
      release: { info in
        guard let info = info else { return }
        Unmanaged<PacBox>.fromOpaque(info).release()
      },
      copyDescription: nil
    )
    let callback: CFProxyAutoConfigurationResultCallback = { client, proxyList, _ in
      let box = Unmanaged<PacBox>.fromOpaque(client).takeUnretainedValue()
      if let list = proxyList as? [[String: Any]] {
        box.proxies = list
      }
      CFRunLoopStop(box.runLoop)
    }
    let source = CFNetworkExecuteProxyAutoConfigurationURL(
      pacURL as CFURL,
      url as CFURL,
      callback,
      &context
    )
    Unmanaged<PacBox>.fromOpaque(boxPtr).release()
    let mode = CFRunLoopMode("pagashell.pac" as CFString)
    CFRunLoopAddSource(runLoop, source, mode)
    CFRunLoopRunInMode(mode, 2.0, false)
    CFRunLoopRemoveSource(runLoop, source, mode)
    CFRunLoopSourceInvalidate(source)
    guard let proxies = box.proxies else { return nil }
    for proxy in proxies {
      guard let type = proxy[kCFProxyTypeKey as String] as? String else { continue }
      if type == (kCFProxyTypeNone as String) { return nil }
      if let mapped = mapProxyEntry(proxy, type: type) { return mapped }
    }
    return nil
  }
}

/// macOS 菜单栏系统托盘与后台 App Nap 抑制管理。
final class MacSystemTray: NSObject, NSMenuDelegate {
  private static let iconSize = NSSize(width: 22, height: 18)

  private final class ServiceBadgeView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  private weak var channel: FlutterMethodChannel?
  var onMenuItemSelected: ((String) -> Void)?
  private var statusItem: NSStatusItem?
  private weak var serviceBadge: NSImageView?
  private var menu = NSMenu()
  private var menuOpen = false
  private var pendingItems: [[String: Any]]?
  private var backgroundActivity: NSObjectProtocol?

  override init() {
    super.init()
    menu.autoenablesItems = false
    menu.delegate = self
  }

  convenience init(channel: FlutterMethodChannel) {
    self.init()
    self.channel = channel
    self.onMenuItemSelected = { [weak channel] id in
      channel?.invokeMethod("onMenuItemSelected", arguments: ["id": id])
    }
  }

  deinit {
    dispose()
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "initialize":
      initialize()
      result(nil)
    case "update":
      guard let args = call.arguments as? [String: Any] else {
        result(FlutterError(code: "tray_invalid", message: "Invalid tray payload", details: nil))
        return
      }
      let tooltip = args["tooltip"] as? String ?? "PagaShell"
      let items = args["items"] as? [[String: Any]] ?? []
      let hasActiveServices = args["hasActiveServices"] as? Bool ?? false
      applyState(tooltip: tooltip, items: items, hasActiveServices: hasActiveServices)
      result(nil)
    case "setBackgroundMode":
      let args = call.arguments as? [String: Any] ?? [:]
      let active = args["active"] as? Bool ?? false
      setBackgroundMode(active)
      result(nil)
    case "dispose":
      dispose()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func initialize() {
    if statusItem != nil { return }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      button.image = makeTrayIcon()
      button.imagePosition = .imageOnly
      button.imageScaling = .scaleProportionallyDown
      button.toolTip = "PagaShell"
      installServiceBadge(on: button)
    }
    item.menu = menu
    statusItem = item
  }

  private func makeTrayIcon() -> NSImage? {
    if let template = NSImage(named: NSImage.Name("TrayIcon"))?.copy() as? NSImage {
      template.size = Self.iconSize
      template.isTemplate = true
      return template
    }
    guard let source = NSImage(named: NSImage.applicationIconName) ?? NSApp.applicationIconImage,
          let icon = source.copy() as? NSImage else {
      return nil
    }
    icon.size = NSSize(width: 18, height: 18)
    icon.isTemplate = false
    return icon
  }

  private func installServiceBadge(on button: NSStatusBarButton) {
    guard let image = NSImage(named: NSImage.Name("TrayServiceBadge")) else { return }
    // Keep the mark as a system-tinted template and draw the green dot above it.
    let badge = ServiceBadgeView(frame: .zero)
    badge.image = image
    badge.imageScaling = .scaleNone
    badge.isHidden = true
    badge.translatesAutoresizingMaskIntoConstraints = false
    button.addSubview(badge)
    NSLayoutConstraint.activate([
      badge.centerXAnchor.constraint(equalTo: button.centerXAnchor),
      badge.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      badge.widthAnchor.constraint(equalToConstant: Self.iconSize.width),
      badge.heightAnchor.constraint(equalToConstant: Self.iconSize.height),
    ])
    serviceBadge = badge
  }

  func applyState(tooltip: String, items: [[String: Any]], hasActiveServices: Bool) {
    initialize()
    statusItem?.button?.toolTip = tooltip
    serviceBadge?.isHidden = !hasActiveServices
    if menuOpen {
      pendingItems = items
      return
    }
    pendingItems = nil
    rebuildMenu(menu, from: items)
  }

  private func rebuildMenu(_ target: NSMenu, from items: [[String: Any]]) {
    target.removeAllItems()
    for raw in items {
      target.addItem(buildMenuItem(raw))
    }
  }

  private func buildMenuItem(_ raw: [String: Any]) -> NSMenuItem {
    let kind = raw["kind"] as? String ?? "normal"
    if kind == "separator" {
      return NSMenuItem.separator()
    }
    let label = raw["label"] as? String ?? ""
    let enabled = raw["enabled"] as? Bool ?? true
    let checked = raw["checked"] as? Bool ?? false
    let id = raw["id"] as? String

    if kind == "submenu" {
      let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
      item.isEnabled = enabled
      let submenu = NSMenu(title: label)
      submenu.autoenablesItems = false
      let children = raw["children"] as? [[String: Any]] ?? []
      rebuildMenu(submenu, from: children)
      item.submenu = submenu
      return item
    }

    let clickable = enabled && id != nil
    let item = NSMenuItem(
      title: label,
      action: clickable ? #selector(onMenuItemClicked(_:)) : nil,
      keyEquivalent: ""
    )
    item.isEnabled = enabled
    if kind == "checkbox" {
      item.state = checked ? .on : .off
    }
    if clickable {
      item.target = self
      item.representedObject = id
    }
    return item
  }

  @objc private func onMenuItemClicked(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String, !id.isEmpty else { return }
    onMenuItemSelected?(id)
  }

  func menuWillOpen(_ menu: NSMenu) {
    if menu === self.menu {
      menuOpen = true
    }
  }

  func menuDidClose(_ menu: NSMenu) {
    if menu === self.menu {
      menuOpen = false
      if let items = pendingItems {
        pendingItems = nil
        rebuildMenu(self.menu, from: items)
      }
    }
  }

  func setBackgroundMode(_ active: Bool) {
    if active {
      if backgroundActivity == nil {
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
          options: .userInitiatedAllowingIdleSystemSleep,
          reason: "Keep PagaShell background services active"
        )
      }
    } else if let activity = backgroundActivity {
      ProcessInfo.processInfo.endActivity(activity)
      backgroundActivity = nil
    }
  }

  func dispose() {
    setBackgroundMode(false)
    pendingItems = nil
    menuOpen = false
    serviceBadge = nil
    if let item = statusItem {
      item.menu = nil
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
    menu.removeAllItems()
  }
}

private final class MacLaunchOverlayView: NSView {
  static let canvasColor = NSColor(name: nil) { appearance in
    let best = appearance.bestMatch(from: [.darkAqua, .aqua])
    if best == .darkAqua {
      return NSColor(srgbRed: 14 / 255, green: 16 / 255, blue: 19 / 255, alpha: 1)
    }
    return NSColor(srgbRed: 247 / 255, green: 249 / 255, blue: 251 / 255, alpha: 1)
  }

  private static let titleColor = NSColor(name: nil) { appearance in
    let best = appearance.bestMatch(from: [.darkAqua, .aqua])
    if best == .darkAqua {
      return NSColor(srgbRed: 231 / 255, green: 236 / 255, blue: 242 / 255, alpha: 1)
    }
    return NSColor(srgbRed: 20 / 255, green: 24 / 255, blue: 31 / 255, alpha: 1)
  }

  private static let accentColor = NSColor(name: nil) { appearance in
    let best = appearance.bestMatch(from: [.darkAqua, .aqua])
    if best == .darkAqua {
      return NSColor(srgbRed: 114 / 255, green: 214 / 255, blue: 189 / 255, alpha: 1)
    }
    return NSColor(srgbRed: 8 / 255, green: 116 / 255, blue: 102 / 255, alpha: 1)
  }

  private let accentBar = NSView()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    setupSubviews()
    applyAppearance()
  }

  required init?(coder: NSCoder) {
    return nil
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    nil
  }

  override func layout() {
    super.layout()
    applyAppearance()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyAppearance()
  }

  private func applyAppearance() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      layer?.backgroundColor = Self.canvasColor.cgColor
      accentBar.layer?.backgroundColor = Self.accentColor.cgColor
    }
  }

  private func setupSubviews() {
    let iconView = NSImageView()
    iconView.image = NSImage(named: NSImage.applicationIconName) ?? NSApp?.applicationIconImage
    iconView.imageScaling = .scaleProportionallyUpOrDown
    iconView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      iconView.widthAnchor.constraint(equalToConstant: 68),
      iconView.heightAnchor.constraint(equalToConstant: 68),
    ])

    let titleLabel = NSTextField(labelWithString: "PagaShell")
    titleLabel.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
    titleLabel.textColor = Self.titleColor
    titleLabel.alignment = .center

    accentBar.wantsLayer = true
    accentBar.layer?.cornerRadius = 1.5
    accentBar.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      accentBar.widthAnchor.constraint(equalToConstant: 96),
      accentBar.heightAnchor.constraint(equalToConstant: 3),
    ])

    let stack = NSStackView(views: [iconView, titleLabel, accentBar])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false

    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }
}
