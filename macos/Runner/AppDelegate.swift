import Cocoa
import Darwin
import FlutterMacOS

@_silgen_name("pagashell_rdp_worker_main")
private func runDesktopWorker() -> Int

@_silgen_name("pagashell_mcp_stdio_main")
private func runMcpStdio() -> Int

private final class MacDaemonAppDelegate: NSObject, NSApplicationDelegate {
  private let tray = MacSystemTray()
  private var daemonHandle: UnsafeMutableRawPointer?
  private var signalSources: [DispatchSourceSignal] = []

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
    tray.onMenuItemSelected = { [weak self] actionId in
      guard let handle = self?.daemonHandle else { return }
      actionId.withCString { ptr in
        pagashell_daemon_tray_menu_selected(handle, ptr)
      }
    }

    let ctx = Unmanaged.passUnretained(self).toOpaque()
    var callbacks = PagaDaemonCallbacks(
      ctx: ctx,
      update_tray: { rawCtx, statePtr in
        guard let rawCtx, let statePtr else { return }
        let delegate = Unmanaged<MacDaemonAppDelegate>.fromOpaque(rawCtx).takeUnretainedValue()
        let state = statePtr.pointee
        let tooltip = state.tooltip.map { String(cString: $0) } ?? "PagaShell"
        let hasActiveServices = state.has_active_services
        let items = MacDaemonAppDelegate.convertTrayItems(state.items, count: Int(state.item_count))
        DispatchQueue.main.async {
          delegate.tray.applyState(
            tooltip: tooltip,
            items: items,
            hasActiveServices: hasActiveServices
          )
        }
      },
      set_background_mode: { rawCtx, active in
        guard let rawCtx else { return }
        let delegate = Unmanaged<MacDaemonAppDelegate>.fromOpaque(rawCtx).takeUnretainedValue()
        DispatchQueue.main.async {
          delegate.tray.setBackgroundMode(active)
        }
      },
      copy_text: { _, textPtr in
        guard let textPtr else { return false }
        let text = String(cString: textPtr)
        let write = { () -> Bool in
          let pasteboard = NSPasteboard.general
          pasteboard.clearContents()
          return pasteboard.setString(text, forType: .string)
        }
        return Thread.isMainThread ? write() : DispatchQueue.main.sync(execute: write)
      },
      exit_loop: { _ in
        DispatchQueue.main.async {
          NSApp.terminate(nil)
        }
      }
    )

    guard let handle = withUnsafePointer(to: &callbacks, { pagashell_daemon_start($0) }) else {
      _exit(1)
    }
    daemonHandle = handle
    installSignalHandlers(handle: handle)
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if let handle = daemonHandle {
      pagashell_daemon_reopen_requested(handle)
    }
    return false
  }

  func applicationWillTerminate(_ notification: Notification) {
    for source in signalSources {
      source.cancel()
    }
    signalSources.removeAll()
    if let handle = daemonHandle {
      daemonHandle = nil
      pagashell_daemon_stop(handle)
    }
    tray.dispose()
  }

  private func installSignalHandlers(handle: UnsafeMutableRawPointer) {
    for sig in [SIGINT, SIGTERM] {
      signal(sig, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      source.setEventHandler { [weak self] in
        if let active = self?.daemonHandle {
          pagashell_daemon_request_quit(active)
        }
      }
      source.resume()
      signalSources.append(source)
    }
    _ = handle
  }

  private static func convertTrayItems(_ ptr: UnsafePointer<PagaTrayItem>?, count: Int) -> [[String: Any]] {
    guard let ptr, count > 0 else { return [] }
    struct Node {
      var id: String?
      var label: String
      var kind: String
      var enabled: Bool
      var checked: Bool
      var parentIndex: Int32
      var children: [Int] = []
    }
    var nodes: [Node] = []
    nodes.reserveCapacity(count)
    for i in 0..<count {
      let item = ptr[i]
      let kind: String
      switch item.kind {
      case 1: kind = "checkbox"
      case 2: kind = "separator"
      case 3: kind = "submenu"
      default: kind = "normal"
      }
      nodes.append(
        Node(
          id: item.id.map { String(cString: $0) },
          label: item.label.map { String(cString: $0) } ?? "",
          kind: kind,
          enabled: item.enabled,
          checked: item.checked,
          parentIndex: item.parent_index
        )
      )
    }
    var roots: [Int] = []
    for i in 0..<nodes.count {
      let parent = Int(nodes[i].parentIndex)
      if parent >= 0 && parent < i {
        nodes[parent].children.append(i)
      } else {
        roots.append(i)
      }
    }
    func materialize(_ index: Int) -> [String: Any] {
      let node = nodes[index]
      var dict: [String: Any] = [
        "label": node.label,
        "kind": node.kind,
        "enabled": node.enabled,
        "checked": node.checked,
      ]
      if let id = node.id {
        dict["id"] = id
      }
      if !node.children.isEmpty {
        dict["children"] = node.children.map(materialize)
      }
      return dict
    }
    return roots.map(materialize)
  }
}

private func runMacDaemon() -> Int32 {
  autoreleasepool {
    let app = NSApplication.shared
    let delegate = MacDaemonAppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
      app.run()
    }
  }
  return 0
}

@main
class AppDelegate: FlutterAppDelegate {
  static func main() {
    if CommandLine.arguments.dropFirst().first == "--mcp-stdio" {
      _exit(Int32(runMcpStdio()))
    }
    // Workers and the background daemon do not initialize Flutter or MainMenu.xib.
    if CommandLine.arguments.count == 2 {
      if CommandLine.arguments[1] == "--pagashell-rdp-worker" {
        _exit(Int32(runDesktopWorker()))
      }
      if CommandLine.arguments[1] == "--pagashell-daemon" {
        _exit(runMacDaemon())
      }
    }
    _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    // Normal windows remain regular Dock applications. The window switches to
    // accessory only while it is explicitly hidden in the menu-bar tray.
    NSApp.setActivationPolicy(.regular)
    super.applicationDidFinishLaunching(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    if let window = mainFlutterWindow as? MainFlutterWindow, window.isHiddenInTray {
      return false
    }
    return true
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag, let window = mainFlutterWindow as? MainFlutterWindow {
      window.reopenFromDock()
    }
    return true
  }

  override func applicationWillTerminate(_ notification: Notification) {
    if let window = mainFlutterWindow as? MainFlutterWindow {
      window.cleanupRdpTextures()
      if !window.exitingToDaemon {
        window.cleanupTray()
      }
    }
    super.applicationWillTerminate(notification)
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
