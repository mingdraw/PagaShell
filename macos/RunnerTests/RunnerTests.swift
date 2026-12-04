import Cocoa
import CoreVideo
import FlutterMacOS
import IOSurface
import XCTest

#if canImport(pagashell)
@testable import pagashell
#endif

@MainActor
class RunnerTests: XCTestCase {

  func testVncDamageUpdatesRecycledSurfaceAndFallsBackWhenHistoryExpires() throws {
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
    let a = VncTextureDamage.Tile(x: 0, y: 0, width: 32, height: 32)
    let b = VncTextureDamage.Tile(x: 32, y: 0, width: 32, height: 32)
    var history = VncTextureDamage()
    history.record(first, damage: [], full: true)
    XCTAssertNil(history.pending(on: second, current: [a], full: false))
    history.record(second, damage: [a], full: false)
    XCTAssertEqual(history.pending(on: first, current: [a, b], full: false), [a, b])
    XCTAssertEqual(history.pending(on: second, current: [b], full: false), [b])
    for _ in 0..<8 { history.record(second, damage: [b], full: false) }
    XCTAssertNil(history.pending(on: first, current: [a], full: false))
    history.record(first, damage: [], full: true)
    XCTAssertNil(history.pending(on: second, current: [a], full: false))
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
