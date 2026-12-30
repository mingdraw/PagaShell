import FlutterMacOS
import ImageIO
import Vision

/// Only accepts a bounded PNG already captured by the remote desktop tools.
/// Vision runs on a private queue and never requests macOS screen access.
final class DesktopTextRecognition {
  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "pagashell.desktop-text", qos: .utility)
  private var busy = false

  init(controller: FlutterViewController) {
    channel = FlutterMethodChannel(
      name: "pagashell/desktopText",
      binaryMessenger: controller.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, reply in
      guard call.method == "recognize" else {
        reply(FlutterMethodNotImplemented)
        return
      }
      guard let self, !self.busy,
        let args = call.arguments as? [String: Any],
        let bytes = args["png"] as? FlutterStandardTypedData,
        bytes.data.count <= 2 * 1024 * 1024,
        let detail = args["detail"] as? Bool
      else {
        reply([])
        return
      }
      self.busy = true
      let data = bytes.data
      self.queue.async {
        let lines = autoreleasepool { Self.read(data, detail: detail) }
        DispatchQueue.main.async {
          self.busy = false
          reply(lines)
        }
      }
    }
  }

  private static func read(_ data: Data, detail: Bool) -> [[Any]] {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let w = properties[kCGImagePropertyPixelWidth] as? Int,
      let h = properties[kCGImagePropertyPixelHeight] as? Int,
      (1...1600).contains(w), (1...1600).contains(h),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return [] }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    // Keep model numbers literal. Use the multilingual recognizer for crops.
    request.recognitionLanguages = detail ? ["zh-Hans", "en-US"] : ["en-US"]
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.004
    do {
      try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    } catch {
      return []
    }
    guard let lines = request.results, lines.count <= 256 else { return [] }
    return lines.compactMap { line -> [Any]? in
      guard let value = line.topCandidates(1).first, value.string.utf16.count <= 256
      else { return nil }
      let rect = VNImageRectForNormalizedRect(line.boundingBox, w, h)
        .integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
      guard !rect.isEmpty else { return nil }
      return [value.string, Int(rect.minX), h - Int(rect.maxY), Int(rect.width), Int(rect.height)]
    }
  }
}
