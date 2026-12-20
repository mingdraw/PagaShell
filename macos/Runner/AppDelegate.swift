import Cocoa
import FlutterMacOS

@_silgen_name("pagashell_rdp_worker_main")
private func runDesktopWorker() -> Int

@main
class AppDelegate: FlutterAppDelegate {
  static func main() {
    // Workers do not initialize AppKit, Flutter, the vault or the tray.
    if CommandLine.arguments.count == 2 {
      if CommandLine.arguments[1] == "--pagashell-rdp-worker" {
        _exit(Int32(runDesktopWorker()))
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
    (mainFlutterWindow as? MainFlutterWindow)?.cleanupRdpTextures()
    (mainFlutterWindow as? MainFlutterWindow)?.cleanupTray()
    super.applicationWillTerminate(notification)
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
