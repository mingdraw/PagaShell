import Accelerate
import CoreVideo
import FlutterMacOS
import Foundation
import IOSurface
import Metal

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
  private static let vncPixelAttributes = [
    kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    kCVPixelBufferMetalCompatibilityKey as String: true,
  ] as CFDictionary
  private static let rgbaToBgra: [UInt8] = [2, 1, 0, 3]
  // The upload thread is the sole writer. The pool only recycles storage
  // after all Flutter raster and Metal references to a snapshot are gone.
  private var pool: CVPixelBufferPool?
  private var poolSize: (width: Int, height: Int)?
  private var vncSurfaces: [IOSurfaceRef] = []
  private var vncDamage = VncTextureDamage()
  private lazy var metalCopy = MetalPixelBufferCopy()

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
    let resized = previous.map {
      CVPixelBufferGetWidth($0) != width || CVPixelBufferGetHeight($0) != height
    } ?? true
    guard !resized || full else { return false }
    let borrowed = frame.source_stride != 0
    let buffer: CVPixelBuffer
    if borrowed {
      if resized {
        vncSurfaces.removeAll(keepingCapacity: true)
        vncDamage = VncTextureDamage()
      }
      guard let slot = acquireVncBuffer(width: width, height: height) else { return false }
      buffer = slot
    } else {
      if poolSize?.width != width || poolSize?.height != height {
        let spec: [String: Any] = [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
          kCVPixelBufferWidthKey as String: width,
          kCVPixelBufferHeightKey as String: height,
          kCVPixelBufferIOSurfacePropertiesKey as String: [:],
          kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        guard CVPixelBufferPoolCreate(nil, nil, spec as CFDictionary, &pool) == kCVReturnSuccess else {
          return false
        }
        poolSize = (width, height)
      }
      let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 5] as CFDictionary
      var pixelBuffer: CVPixelBuffer?
      guard let pool = pool,
            CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &pixelBuffer)
              == kCVReturnSuccess, let slot = pixelBuffer else { return false }
      buffer = slot
    }
    let surface = borrowed ? CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() : nil
    guard !borrowed || surface != nil else { return false }
    // Only packed RDP patches need to copy the previous IOSurface first.
    let copiedOnGpu = !borrowed && !full &&
      previous.map { metalCopy?.copy($0, to: buffer) == true } == true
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
      if frame.pixel_format == PAGA_RDP_PIXEL_BGRA8888 {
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
    var damage = Set<VncTextureDamage.Tile>()
    if let surface = surface {
      if let tiles = frame.tiles {
        for index in 0..<frame.tile_count {
          let tile = tiles[index]
          damage.insert(.init(x: Int(tile.x), y: Int(tile.y),
                              width: Int(tile.width), height: Int(tile.height)))
        }
      }
      if let pending = vncDamage.pending(on: surface, current: damage, full: full) {
        for tile in pending {
          guard blit(tile.x, tile.y, tile.width, tile.height, tile.x, tile.y) else { return false }
        }
      } else {
        // A new or very old slot can use the current Rust pixels as a full base.
        guard blit(0, 0, width, height, 0, 0) else { return false }
      }
    } else if full {
      guard blit(0, 0, width, height, 0, 0) else { return false }
    } else {
      guard let previous = previous, let tiles = frame.tiles else { return false }
      if !copiedOnGpu {
        guard CVPixelBufferGetPixelFormatType(previous) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
        guard let from = CVPixelBufferGetBaseAddress(previous) else { return false }
        let fromStride = CVPixelBufferGetBytesPerRow(previous)
        for y in 0..<height {
          memcpy(base.advanced(by: y * stride), from.advanced(by: y * fromStride), width * 4)
        }
      }
      for index in 0..<frame.tile_count {
        let tile = tiles[index]
        guard blit(Int(tile.x), Int(tile.y), Int(tile.width), Int(tile.height),
                   Int(tile.source_x), Int(tile.source_y)) else { return false }
      }
    }
    let unlocked = CVPixelBufferUnlockBaseAddress(buffer, [])
    bufferLocked = false
    guard unlocked == kCVReturnSuccess else { return false }
    if let surface = surface {
      vncDamage.record(surface, damage: damage, full: full)
    }
    return publish(buffer)
  }

  private func acquireVncBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    let attributes = Self.vncPixelAttributes
    // Own each backing IOSurface without a permanent CVPixelBuffer wrapper.
    // Creating a wrapper marks the surface in use, so check before wrapping.
    if let index = vncSurfaces.firstIndex(where: { !IOSurfaceIsInUse($0) }) {
      if index < 3, vncSurfaces.count == 4, !IOSurfaceIsInUse(vncSurfaces[3]) {
        vncDamage.forget(vncSurfaces.removeLast())
      }
      var wrapper: Unmanaged<CVPixelBuffer>?
      guard CVPixelBufferCreateWithIOSurface(nil, vncSurfaces[index], attributes, &wrapper)
              == kCVReturnSuccess else { return nil }
      return wrapper?.takeRetainedValue()
    }
    // Use one extra slot when the raster thread retains all three.
    guard vncSurfaces.count < 4 else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
            == kCVReturnSuccess, let buffer = buffer,
          let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
    vncSurfaces.append(surface)
    return buffer
  }
}

struct VncTextureDamage {
  struct Tile: Hashable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
  }

  private var revision: UInt64 = 0
  private var history: [(revision: UInt64, tiles: Set<Tile>)] = []
  private var slots: [IOSurfaceID: UInt64] = [:]

  func pending(on surface: IOSurfaceRef, current: Set<Tile>, full: Bool) -> Set<Tile>? {
    guard !full, let base = slots[IOSurfaceGetID(surface)],
          base >= (history.first.map { $0.revision - 1 } ?? revision) else { return nil }
    var result = current
    for change in history where change.revision > base {
      result.formUnion(change.tiles)
    }
    return result
  }

  mutating func record(_ surface: IOSurfaceRef, damage: Set<Tile>, full: Bool) {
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

private final class MetalPixelBufferCopy {
  private let queue: MTLCommandQueue
  private let cache: CVMetalTextureCache

  init?() {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue() else { return nil }
    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess,
          let cache = cache else { return nil }
    self.queue = queue
    self.cache = cache
  }

  private func texture(_ buffer: CVPixelBuffer) -> CVMetalTexture? {
    guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
    var result: CVMetalTexture?
    guard CVMetalTextureCacheCreateTextureFromImage(
      nil, cache, buffer, nil, .bgra8Unorm, CVPixelBufferGetWidth(buffer),
      CVPixelBufferGetHeight(buffer), 0, &result
    ) == kCVReturnSuccess else { return nil }
    return result
  }

  func copy(_ previous: CVPixelBuffer, to next: CVPixelBuffer) -> Bool {
    guard let source = texture(previous), let destination = texture(next),
          let from = CVMetalTextureGetTexture(source), let to = CVMetalTextureGetTexture(destination),
          let command = queue.makeCommandBuffer(),
          let blit = command.makeBlitCommandEncoder() else { return false }
    blit.copy(
      from: from, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
      sourceSize: MTLSize(width: from.width, height: from.height, depth: 1),
      to: to, destinationSlice: 0, destinationLevel: 0,
      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
    )
    blit.endEncoding()
    command.commit()
    withExtendedLifetime((source, destination)) { command.waitUntilCompleted() }
    return command.status == .completed
  }
}
