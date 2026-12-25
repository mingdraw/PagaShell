import Cocoa
import CoreVideo
import FlutterMacOS
import IOSurface
import ScreenCaptureKit
import XCTest

#if canImport(pagashell)
@testable import pagashell
#endif

@MainActor
class RunnerTests: XCTestCase {

  func testDockVisibilityFromLaunchThroughMinimizeAndTrayRestore() {
    // MCP stdio and remote desktop workers also use this bundle.
    XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LSUIElement") as? Bool, true)
    XCTAssertEqual(NSApp.activationPolicy(), .regular)

    // Flutter can still be showing and focusing its own window during startup.
    let window = MainFlutterWindow(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.makeKeyAndOrderFront(nil)
    let minimized = expectation(forNotification: NSWindow.didMiniaturizeNotification, object: window)
    window.miniaturize(nil)
    wait(for: [minimized], timeout: 3)
    XCTAssertTrue(window.isMiniaturized)
    XCTAssertEqual(NSApp.activationPolicy(), .regular)
    let restored = expectation(forNotification: NSWindow.didDeminiaturizeNotification, object: window)
    window.deminiaturize(nil)
    wait(for: [restored], timeout: 3)

    window.hideWindowToTray()
    XCTAssertTrue(window.isHiddenInTray)
    XCTAssertFalse(window.isVisible)
    XCTAssertEqual(NSApp.activationPolicy(), .accessory)
    window.showWindowFromTray()
    XCTAssertFalse(window.isHiddenInTray)
    XCTAssertEqual(NSApp.activationPolicy(), .regular)
    XCTAssertTrue(window.isVisible)
  }

  func testDesktopDamageRecoversMissingPatchesAndExpiresOldSurfaces() throws {
    func surface() throws -> IOSurfaceRef {
      var buffer: CVPixelBuffer?
      let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
      XCTAssertEqual(
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, attributes, &buffer),
        kCVReturnSuccess
      )
      return try XCTUnwrap(CVPixelBufferGetIOSurface(try XCTUnwrap(buffer))?.takeUnretainedValue())
    }
    let first = try surface()
    let second = try surface()
    let a = DesktopTextureDamage.Tile(x: 0, y: 0, width: 32, height: 32)
    let b = DesktopTextureDamage.Tile(x: 32, y: 0, width: 32, height: 32)
    var history = DesktopTextureDamage()
    history.record(first, damage: [], full: true)
    XCTAssertNil(history.missing(on: second, replacing: [a]))
    history.record(second, damage: [a], full: false)
    XCTAssertEqual(history.missing(on: first, replacing: [b]), [a])
    XCTAssertEqual(history.missing(on: first, replacing: [a]), [])
    XCTAssertEqual(history.missing(on: second, replacing: [b]), [])
    history.record(second, damage: [b], full: false)
    XCTAssertEqual(history.missing(on: first, replacing: [a]), [b])
    XCTAssertEqual(history.missing(on: first, replacing: []), [b, a])
    history.record(second, damage: [b], full: false)
    XCTAssertEqual(history.missing(on: first, replacing: []), [b, a])
    let inset = DesktopTextureDamage.Tile(x: 2, y: 4, width: 26, height: 20)
    let missing = try XCTUnwrap(history.missing(on: first, replacing: [inset]))
    for y in 0..<64 {
      for x in 0..<64 {
        let count = (missing + [inset]).filter {
          ($0.x..<($0.x + $0.width)).contains(x) && ($0.y..<($0.y + $0.height)).contains(y)
        }.count
        XCTAssertEqual(count, y < 32 ? 1 : 0)
      }
    }
    let large = DesktopTextureDamage.Tile(x: 0, y: 0, width: 64, height: 50)
    history.record(second, damage: [large], full: false)
    XCTAssertNil(history.missing(on: first, replacing: []))
    for _ in 0..<8 { history.record(second, damage: [b], full: false) }
    XCTAssertNil(history.missing(on: first, replacing: [a]))
    history.record(first, damage: [], full: true)
    XCTAssertNil(history.missing(on: second, replacing: [a]))
    history.forget(first)
    XCTAssertNil(history.missing(on: first, replacing: [b]))

    // A moving window can cover parts of two older patches. The separate
    // marker is redrawn in both frames and needs no recovery.
    let marker = DesktopTextureDamage.Tile(x: 52, y: 60, width: 4, height: 2)
    let window = DesktopTextureDamage.Tile(x: 8, y: 0, width: 48, height: 32)
    history.record(first, damage: [], full: true)
    history.record(second, damage: [a, b, marker], full: false)
    XCTAssertEqual(history.missing(on: first, replacing: [marker, window]), [
      DesktopTextureDamage.Tile(x: 0, y: 0, width: 8, height: 32),
      DesktopTextureDamage.Tile(x: 56, y: 0, width: 8, height: 32),
    ])
    // Fragmented updates keep the complete history without clipping.
    let many = Array(repeating: marker, count: 8) + [window]
    XCTAssertEqual(history.missing(on: first, replacing: many), [a, b, marker])
  }

  func testGlassBlurRespectsWindowCorners() async throws {
    guard #available(macOS 14.4, *), let apply = MacWindowBlur.apply else {
      throw XCTSkip("Requires per-window capture and adjustable background blur")
    }
    let window = MainFlutterWindow(
      contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isOpaque = false
    window.backgroundColor = MacWindowBlur.backgroundColor
    window.contentView?.wantsLayer = true
    window.contentView?.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
    window.center()
    window.makeKeyAndOrderFront(nil)
    window.displayIfNeeded()
    CATransaction.flush()
    // 等待窗口第一次显示及每次半径切换提交给 WindowServer，避免读到前一帧。
    let settleTime: UInt64 = 200_000_000
    try await Task.sleep(nanoseconds: settleTime)

    // 只读取本进程的测试窗口。去除系统阴影，直接检查圆角外的透明像素。
    let id = CGWindowID(window.windowNumber)
    for radius: Int32 in [18, 0, 18] {
      XCTAssertTrue(apply(id, radius))
      try await Task.sleep(nanoseconds: settleTime)
      let content = try await SCShareableContent.currentProcess
      let source = try XCTUnwrap(content.windows.first { $0.windowID == id })
      let config = SCStreamConfiguration()
      config.width = Int(source.frame.width * window.backingScaleFactor)
      config.height = Int(source.frame.height * window.backingScaleFactor)
      config.ignoreShadowsSingleWindow = true
      config.showsCursor = false
      let image = try await SCScreenshotManager.captureImage(
        contentFilter: SCContentFilter(desktopIndependentWindow: source), configuration: config
      )
      let bitmap = NSBitmapImageRep(cgImage: image)
      let center = try XCTUnwrap(bitmap.colorAt(x: image.width / 2, y: image.height / 2))
      // 单窗口截图会把模糊背景合入图像。先验证当前帧确实反映了本次调整。
      XCTAssertEqual(center.alphaComponent, radius == 0 ? 0.68 : 1, accuracy: 0.02)
      for x in [0, image.width - 1] {
        for y in [0, image.height - 1] {
          let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y))
          XCTAssertEqual(pixel.alphaComponent, 0, "radius \(radius), corner (\(x), \(y))")
        }
      }
    }
  }

  func testTitleBarLeavesContentInteractiveAndButtonsCenteredAfterResize() throws {
    _ = NSApplication.shared
    let window = MainFlutterWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    let content = NSView()
    window.contentView = content
    window.setTitleBarHeight(36, buttonCenterFromTop: 18)

    for size in [NSSize(width: 1200, height: 760), NSSize(width: 1000, height: 640)] {
      window.setContentSize(size)
      window.update()
      window.layoutIfNeeded()
      let frameView = try XCTUnwrap(content.superview)

      for x in [120, content.bounds.midX, content.bounds.maxX - 20] {
        for top in [4.0, 18.0, 35.0] {
          let contentPoint = NSPoint(x: x, y: content.bounds.maxY - top)
          let point = content.convert(
            contentPoint, to: frameView
          )
          let hit = frameView.hitTest(point)
          XCTAssertTrue(
            hit === content || hit?.isDescendant(of: content) == true,
            "Header at (\(x), \(top)) must reach content, got \(String(describing: hit))"
          )
        }
      }

      for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        let button = try XCTUnwrap(window.standardWindowButton(type))
        let center = button.convert(
          NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: frameView
        )
        let hit = frameView.hitTest(center)
        XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true)
        let contentCenter = content.convert(center, from: frameView)
        XCTAssertEqual(content.bounds.maxY - contentCenter.y, 18, accuracy: 0.5)
      }
    }
  }

  func testCustomHeaderDisablesAutomaticMovementBeforeMouseDown() throws {
    _ = NSApplication.shared
    let window = DragProbeWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    let content = NSView()
    window.contentView = content
    window.setTitleBarHeight(36, buttonCenterFromTop: 18)
    XCTAssertFalse(window.isMovable, "Disable automatic titlebar dragging before the first mouse-down")

    func event(_ type: NSEvent.EventType, number: Int) throws -> NSEvent {
      let point = content.convert(
        NSPoint(x: 300, y: content.bounds.maxY - 35), to: nil
      )
      return try XCTUnwrap(NSEvent.mouseEvent(
        with: type,
        location: point,
        modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber,
        context: nil,
        eventNumber: number,
        clickCount: 1,
        pressure: type == .leftMouseUp ? 0 : 1
      ))
    }

    window.sendEvent(try event(.leftMouseDown, number: 1))
    XCTAssertFalse(window.isMovable)
    window.sendEvent(try event(.leftMouseDragged, number: 2))
    XCTAssertFalse(window.isMovable)
    XCTAssertNil(window.dragEvent)
    window.sendEvent(try event(.leftMouseUp, number: 3))
    XCTAssertFalse(window.isMovable)

    let down = try event(.leftMouseDown, number: 4)
    window.sendEvent(down)
    window.startWindowDrag()
    XCTAssertTrue(window.dragEvent === down, "Explicit dragging must use the original mouse-down event")
    XCTAssertFalse(window.movableDuringDrag)
    XCTAssertFalse(window.isMovable, "Explicit dragging must not re-enable automatic titlebar dragging")

    window.sendEvent(try event(.leftMouseDown, number: 5))
    window.resignKey()
    XCTAssertFalse(window.isMovable, "Losing focus must preserve the custom header's drag policy")

    window.isMovable = false
    window.sendEvent(try event(.leftMouseDown, number: 6))
    window.sendEvent(try event(.leftMouseUp, number: 7))
    XCTAssertFalse(window.isMovable)
  }

}

@MainActor
private class DragProbeWindow: MainFlutterWindow {
  var dragEvent: NSEvent?
  var movableDuringDrag = false

  override func performDrag(with event: NSEvent) {
    dragEvent = event
    movableDuringDrag = isMovable
  }
}
