import Cocoa
import Darwin
import FlutterMacOS

@_silgen_name("pagashell_rdp_worker_main")
private func runDesktopWorker() -> Int

@_silgen_name("pagashell_mcp_stdio_main")
private func runMcpStdio() -> Int

@main
class AppDelegate: FlutterAppDelegate {
  static func main() {
    if CommandLine.arguments.dropFirst().first == "--mcp-stdio" {
      _exit(Int32(runMcpStdio()))
    }
    if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--pagashell-rdp-worker" {
      _exit(Int32(runDesktopWorker()))
    }
    // Only the main window belongs in the Dock. MCP and desktop workers
    // share this executable and exit above without activating AppKit.
    NSApplication.shared.setActivationPolicy(.regular)
    _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    if let window = mainFlutterWindow as? MainFlutterWindow, window.isHiddenInTray {
      return false
    }
    return true
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if let window = mainFlutterWindow as? MainFlutterWindow, !flag || !window.isKeyWindow {
      window.reopenFromDock()
    }
    return true
  }

  override func applicationWillTerminate(_ notification: Notification) {
    if let window = mainFlutterWindow as? MainFlutterWindow {
      window.cleanupRdpTextures()
      window.cleanupTray()
    }
    super.applicationWillTerminate(notification)
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
