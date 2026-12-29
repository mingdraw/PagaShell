import Cocoa
import FlutterMacOS

/// One native window per remote desktop. Every view belongs to the main
/// engine, so Flutter can move the existing panel and its texture between views.
final class DesktopWindows {
  private let engine: FlutterEngine
  private let channel: FlutterMethodChannel
  private weak var main: MainFlutterWindow?
  private var windows: [Int64: DesktopWindow] = [:]
  var hasWindows: Bool { !windows.isEmpty }

  // Flutter 3.50 exposes the multi-view switch on the engine, but not yet
  // in its public Swift header. Configure it before loading any NSView. Keep
  // view zero for runApp, the plugin registrars and the application delegate.
  private static let multiView = NSSelectorFromString("enableMultiView")

  static func mainController() -> FlutterViewController {
    let engine = FlutterEngine(name: "io.flutter", project: nil, allowHeadlessExecution: true)
    let controller = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    if engine.responds(to: multiView) {
      engine.viewController = nil
      engine.perform(multiView)
      engine.viewController = controller
    }
    return controller
  }

  init(main: MainFlutterWindow, controller: FlutterViewController) {
    self.main = main
    engine = controller.engine
    channel = FlutterMethodChannel(
      name: "pagashell/desktopWindows", binaryMessenger: engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      self.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    if call.method == "create" {
      guard engine.responds(to: Self.multiView), let title = args?["title"] as? String else {
        result(FlutterError(code: "unavailable", message: "Multiple views unavailable", details: nil))
        return
      }
      let desktop = DesktopWindow(
        engine: engine, title: title, screen: main?.screen, channel: channel
      )
      windows[desktop.id] = desktop
      result(desktop.id)
      return
    }
    guard let id = (args?["viewId"] as? NSNumber)?.int64Value, let desktop = windows[id] else {
      result(false)
      return
    }
    switch call.method {
    case "show":
      desktop.present(result)
    case "leave":
      desktop.leave(result)
    case "activate":
      desktop.activate()
      result(true)
    case "destroy":
      windows.removeValue(forKey: id)
      desktop.destroy()
      if windows.isEmpty && main?.isHiddenInTray == true {
        NSApp.setActivationPolicy(.accessory)
      }
      result(true)
    case "requestClose":
      desktop.window.performClose(nil)
      result(true)
    case "isFullscreen":
      result(desktop.fullscreen)
    case "isNativeFullscreen":
      result(!desktop.window.fillsScreen && desktop.window.styleMask.contains(.fullScreen))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func closeAll() {
    channel.setMethodCallHandler(nil)
    for desktop in windows.values { desktop.destroy() }
    windows.removeAll()
  }
}

private final class RemoteWindow: NSWindow {
  var fillsScreen = false
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    fillsScreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
  }
}

private final class DesktopWindow: NSObject, NSWindowDelegate {
  let window: RemoteWindow
  let id: Int64
  var fullscreen: Bool { window.fillsScreen || window.styleMask.contains(.fullScreen) }
  private let channel: FlutterMethodChannel
  private var entering: FlutterResult?
  private var leaving: FlutterResult?
  private var retriedLeave = false

  init(engine: FlutterEngine, title: String, screen: NSScreen?, channel: FlutterMethodChannel) {
    let view = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    view.backgroundColor = .black
    id = Int64(view.viewIdentifier)
    self.channel = channel
    window = RemoteWindow(
      contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false, screen: screen
    )
    super.init()
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.tabbingMode = .disallowed
    window.collectionBehavior = [.fullScreenPrimary]
    window.backgroundColor = .black
    window.title = title
    window.contentViewController = view
    window.delegate = self
    window.center()
  }

  private func event(_ name: String) {
    channel.invokeMethod(name, arguments: id)
  }

  func activate() {
    if window.isMiniaturized { window.deminiaturize(nil) }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func present(_ result: @escaping FlutterResult) {
    activate()
    if fullscreen { result(true); return }
    entering = result
    DispatchQueue.main.async { [weak self] in
      guard let self, self.entering != nil else { return }
      self.window.toggleFullScreen(nil)
    }
  }

  func leave(_ result: @escaping FlutterResult) {
    if window.fillsScreen || !window.styleMask.contains(.fullScreen) { result(true); return }
    leaving = result
    retriedLeave = false
    DispatchQueue.main.async { [weak self] in
      guard let self, self.leaving != nil else { return }
      self.window.toggleFullScreen(nil)
    }
  }

  func destroy() {
    window.delegate = nil
    entering?(false)
    leaving?(false)
    entering = nil
    leaving = nil
    window.orderOut(nil)
    window.close()
    window.contentViewController = nil
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    event("close")
    return false
  }

  func windowDidEnterFullScreen(_ notification: Notification) {
    entering?(true)
    entering = nil
  }

  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    // Some window managers and remote console sessions deny a new Space.
    // Use an independent, screen-sized window without changing app-wide
    // presentation flags, raising it above other apps or hiding the main view.
    guard let result = entering else { return }
    entering = nil
    guard let screen = window.screen ?? NSScreen.main else { result(false); return }
    self.window.fillsScreen = true
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.setFrame(screen.frame, display: true)
    result(window.frame.equalTo(screen.frame))
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    if let result = leaving {
      leaving = nil
      result(true)
    } else {
      event("exit")
    }
  }

  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    guard let result = leaving else { return }
    if retriedLeave {
      leaving = nil
      result(!window.styleMask.contains(.fullScreen))
      return
    }
    // A Space switch can still be animating after didBecomeKey. AppKit
    // rejects a simultaneous exit. Confirm the style before trying once more.
    retriedLeave = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self, self.leaving != nil else { return }
      if self.window.styleMask.contains(.fullScreen) {
        self.window.toggleFullScreen(nil)
      } else {
        self.leaving = nil
        result(true)
      }
    }
  }

  func windowDidBecomeKey(_ notification: Notification) { event("focus") }
  func windowDidResignKey(_ notification: Notification) { event("blur") }
  func windowDidMiniaturize(_ notification: Notification) { event("hide") }
  func windowDidDeminiaturize(_ notification: Notification) { event("restore") }
}
