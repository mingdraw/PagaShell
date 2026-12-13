import Accelerate
import CoreVideo
import FlutterMacOS
import Foundation
import IOSurface

final class MacRdpTextureRegistry {
  private let registry: FlutterTextureRegistry
  private let channel: FlutterMethodChannel
  private var textures: [UInt32: MacRdpTexture] = [:]

  init(controller: FlutterViewController) {
    registry = controller.registrar(forPlugin: "PagaRdpTexture").textures
    channel = FlutterMethodChannel(
      name: "pagashell/rdpTexture", binaryMessenger: controller.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self, let rawID = call.arguments as? Int,
            let session = UInt32(exactly: rawID) else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "attach": result(self.attach(session))
      case "detach": self.detach(session); result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private func attach(_ session: UInt32) -> Bool {
    guard textures[session] == nil else { return false }
    let texture = MacRdpTexture(registry)
    texture.id = registry.register(texture)
    guard texture.id != -1 else { return false }
    let context = Unmanaged.passRetained(texture)
    guard pagashell_rdp_texture_attach(
      session, texture.id, context.toOpaque(),
      { context, frame in
        guard let context = context, let frame = frame else { return false }
        return Unmanaged<MacRdpTexture>.fromOpaque(context).takeUnretainedValue().submit(frame)
      },
      { context in
        if let context = context { Unmanaged<MacRdpTexture>.fromOpaque(context).release() }
      }
    ) else {
      context.release()
      registry.unregisterTexture(texture.id)
      return false
    }
    _ = pagashell_rdp_texture_attach_gpu(
      session,
      { context, surface in
        guard let context = context, let surface = surface else { return false }
        return Unmanaged<MacRdpTexture>.fromOpaque(context).takeUnretainedValue().submitGpu(surface)
      },
      0
    )
    textures[session] = texture
    return true
  }

  private func detach(_ session: UInt32) {
    guard let texture = textures.removeValue(forKey: session) else { return }
    texture.stop()
    pagashell_rdp_texture_detach(session)
    registry.unregisterTexture(texture.id)
  }

  func close() {
    channel.setMethodCallHandler(nil)
    for session in Array(textures.keys) { detach(session) }
  }
}

private final class MacRdpTexture: NSObject, FlutterTexture {
  var id: Int64 = -1
  private weak var registry: FlutterTextureRegistry?
  private let lock = NSLock()
  private let uploadLock = NSLock()
  private var latest: CVPixelBuffer?
  private var pendingNotification = false
  private var closed = false
  private static let pixelAttributes = [
    kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    kCVPixelBufferMetalCompatibilityKey as String: true,
  ] as CFDictionary
  private static let rgbaToBgra: [UInt8] = [2, 1, 0, 3]
  // A slot can lag behind the latest image while Flutter is reading it.
  private var surfaces: [IOSurfaceRef] = []
  private var history = DesktopTextureDamage()

  init(_ registry: FlutterTextureRegistry) {
    self.registry = registry
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    return latest.map { Unmanaged.passRetained($0) }
  }

  func stop() {
    lock.lock()
    closed = true
    latest = nil
    lock.unlock()
  }

  func submitGpu(_ pointer: UnsafePointer<PagaRdpGpuSurfaceView>) -> Bool {
    let surface = pointer.pointee
    guard surface.kind == PAGA_RDP_GPU_SURFACE_CV_PIXEL_BUFFER.rawValue,
          surface.handle != 0,
          surface.width > 0,
          surface.height > 0,
          let raw = UnsafeRawPointer(bitPattern: UInt(surface.handle)) else {
      return false
    }
    let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeUnretainedValue()
    guard CVPixelBufferGetWidth(buffer) == Int(surface.width),
          CVPixelBufferGetHeight(buffer) == Int(surface.height) else {
      return false
    }
    uploadLock.lock()
    defer { uploadLock.unlock() }
    // An external GPU frame has no CPU patch history, even at the same size.
    if !surfaces.isEmpty {
      surfaces.removeAll()
      history = DesktopTextureDamage()
    }
    return publish(buffer)
  }

  private func publish(_ buffer: CVPixelBuffer) -> Bool {
    lock.lock()
    guard !closed else { lock.unlock(); return false }
    latest = buffer
    let notify = !pendingNotification
    pendingNotification = true
    lock.unlock()
    if notify {
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.lock.lock()
        self.pendingNotification = false
        let active = !self.closed
        self.lock.unlock()
        if active { self.registry?.textureFrameAvailable(self.id) }
      }
    }
    return true
  }

  func submit(_ pointer: UnsafePointer<PagaRdpFrameView>) -> Bool {
    uploadLock.lock()
    defer { uploadLock.unlock() }
    lock.lock()
    let previous = latest
    let active = !closed
    lock.unlock()
    guard active else { return false }
    let frame = pointer.pointee
    if frame.rgba_len == 0 { return previous != nil }
    guard PagaRdpFrameHasValidPixels(pointer), let rgba = frame.rgba else { return false }
    let width = Int(frame.width), height = Int(frame.height)
    let full = PagaRdpFrameIsFull(pointer)
    let wrapped = PagaRdpFrameIsWrapped(pointer)
    let resized = previous.map {
      CVPixelBufferGetWidth($0) != width || CVPixelBufferGetHeight($0) != height
    } ?? true
    guard !resized || full || wrapped else { return false }
    let borrowed = frame.source_stride != 0
    // Keep the existing slot budgets for VNC (BGRA) and RDP (RGBA).
    let bgra = frame.pixel_format == PAGA_RDP_PIXEL_BGRA8888
    if resized {
      surfaces.removeAll(keepingCapacity: true)
      history = DesktopTextureDamage()
    }
    guard let buffer = acquireBuffer(width: width, height: height, limit: bgra ? 4 : 5),
          let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return false }
    guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
    var bufferLocked = true
    defer {
      if bufferLocked { CVPixelBufferUnlockBaseAddress(buffer, []) }
    }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let sourceStride = PagaRdpFrameSourceStride(pointer)

    func blit(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ sx: Int, _ sy: Int) -> Bool {
      let source = rgba.advanced(by: sy * sourceStride + sx * 4)
      let target = base.advanced(by: y * stride + x * 4)
      if bgra {
        if w * 4 == stride && stride == sourceStride {
          memcpy(target, source, stride * h)
          return true
        }
        for row in 0..<h {
          memcpy(target.advanced(by: row * stride), source.advanced(by: row * sourceStride), w * 4)
        }
        return true
      }
      var input = vImage_Buffer(
        data: UnsafeMutableRawPointer(mutating: source),
        height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: sourceStride
      )
      var output = vImage_Buffer(
        data: target,
        height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: stride
      )
      return vImagePermuteChannels_ARGB8888(&input, &output, Self.rgbaToBgra, 0) == kvImageNoError
    }
    let tiles = UnsafeBufferPointer(start: frame.tiles, count: frame.tile_count)
    let damage = tiles.map {
      DesktopTextureDamage.Tile(x: Int($0.x), y: Int($0.y),
                                width: Int($0.width), height: Int($0.height))
    }
    // Two full-width strips can replace the base even on a fresh slot.
    let missing = full || wrapped ? [] : history.missing(on: surface, replacing: damage)
    // If an upload fails after writing some pixels the slot has no valid base.
    history.forget(surface)
    if full || (borrowed && missing == nil) {
      guard blit(0, 0, width, height, 0, 0) else { return false }
    } else {
      if borrowed, let missing = missing {
        // A linear source also contains every intervening change.
        for tile in missing {
          guard blit(tile.x, tile.y, tile.width, tile.height, tile.x, tile.y) else { return false }
        }
      } else if missing?.isEmpty != true {
        // Packed tiles only describe the new pixels. Recover any intervening
        // changes from the last published image before applying this patch.
        guard let previous = previous,
              CVPixelBufferGetPixelFormatType(previous) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
        guard let from = CVPixelBufferGetBaseAddress(previous) else { return false }
        let fromStride = CVPixelBufferGetBytesPerRow(previous)
        for tile in missing ?? [.init(x: 0, y: 0, width: width, height: height)] {
          let column = tile.x * 4
          for y in tile.y..<(tile.y + tile.height) {
            memcpy(base.advanced(by: y * stride + column),
                   from.advanced(by: y * fromStride + column), tile.width * 4)
          }
        }
      }
      for tile in tiles {
        guard blit(Int(tile.x), Int(tile.y), Int(tile.width), Int(tile.height),
                   Int(tile.source_x), Int(tile.source_y)) else { return false }
      }
    }
    let unlocked = CVPixelBufferUnlockBaseAddress(buffer, [])
    bufferLocked = false
    guard unlocked == kCVReturnSuccess else { return false }
    history.record(surface, damage: damage, full: full || wrapped)
    return publish(buffer)
  }

  private func acquireBuffer(width: Int, height: Int, limit: Int) -> CVPixelBuffer? {
    let attributes = Self.pixelAttributes
    // Own each backing IOSurface without a permanent CVPixelBuffer wrapper.
    // Creating a wrapper marks the surface in use, so check before wrapping.
    if let index = surfaces.firstIndex(where: { !IOSurfaceIsInUse($0) }) {
      if index < 3, surfaces.count > 3, let last = surfaces.last, !IOSurfaceIsInUse(last) {
        history.forget(surfaces.removeLast())
      }
      var wrapper: Unmanaged<CVPixelBuffer>?
      guard CVPixelBufferCreateWithIOSurface(nil, surfaces[index], attributes, &wrapper)
              == kCVReturnSuccess else { return nil }
      return wrapper?.takeRetainedValue()
    }
    guard surfaces.count < limit else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
            == kCVReturnSuccess, let buffer = buffer,
          let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
    surfaces.append(surface)
    return buffer
  }
}

struct DesktopTextureDamage {
  struct Tile: Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    var area: Int { width * height }

    // A scrolling or moving rectangle usually covers most of the old one.
    func appendOutside(_ cover: Tile, to output: inout [Tile]) {
      let left = max(x, cover.x), right = min(x + width, cover.x + cover.width)
      let top = max(y, cover.y), bottom = min(y + height, cover.y + cover.height)
      guard left < right, top < bottom else { output.append(self); return }
      if y < top { output.append(Tile(x: x, y: y, width: width, height: top - y)) }
      if bottom < y + height {
        output.append(Tile(x: x, y: bottom, width: width, height: y + height - bottom))
      }
      if x < left { output.append(Tile(x: x, y: top, width: left - x, height: bottom - top)) }
      if right < x + width {
        output.append(Tile(x: right, y: top, width: x + width - right, height: bottom - top))
      }
    }
  }

  private var revision: UInt64 = 0
  private var history: [(revision: UInt64, tiles: [Tile])] = []
  private var slots: [IOSurfaceID: UInt64] = [:]

  // nil requests a complete base. An empty list needs only the new patch.
  func missing(on surface: IOSurfaceRef, replacing current: [Tile]) -> [Tile]? {
    guard let base = slots[IOSurfaceGetID(surface)],
          base >= (history.first.map { $0.revision - 1 } ?? revision) else { return nil }
    var result: [Tile] = []
    var last = current
    // A drag may include the exposed strips and a cursor alongside the window.
    // Clip against one large replacement, keeping the fragment count bounded.
    let cover = current.count <= 8 ? current.max { $0.area < $1.area } : nil
    for change in history.reversed() {
      if change.revision <= base { break }
      let tiles = change.tiles
      if tiles == last || tiles == current { continue }
      last = tiles
      if let cover, tiles.count <= 8 {
        for tile in tiles where !current.contains(tile) {
          tile.appendOutside(cover, to: &result)
        }
      } else {
        result.append(contentsOf: tiles)
      }
    }
    // Several large intervening patches can cost more than a fresh base.
    if result.count > 1 {
      let limit = IOSurfaceGetWidth(surface) * IOSurfaceGetHeight(surface)
      if result.reduce(0, { $0 + $1.area }) >= limit { return nil }
    }
    return result
  }

  mutating func record(_ surface: IOSurfaceRef, damage: [Tile], full: Bool) {
    revision += 1
    if full {
      history.removeAll(keepingCapacity: true)
      slots.removeAll(keepingCapacity: true)
    } else {
      history.append((revision, damage))
      if history.count > 8 { history.removeFirst() }
    }
    slots[IOSurfaceGetID(surface)] = revision
  }

  mutating func forget(_ surface: IOSurfaceRef) {
    slots.removeValue(forKey: IOSurfaceGetID(surface))
  }
}
