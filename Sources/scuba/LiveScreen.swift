import Foundation
import ScreenCaptureKit
import CoreMedia

/// Keeps only the latest local frame. The task loop requests a JPEG when it needs
/// a decision. A missing, stale or pre-action frame always requires a new capture.
final class LiveScreen: NSObject, SCStreamOutput, SCStreamDelegate {
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "scuba.frames", qos: .userInitiated)
  private var target: Display?
  private var stream: SCStream?
  private var latest: (CVPixelBuffer, Double)?
  private var afterAction = 0.0
  private var closed = false
  private var generation = 0

  static func usable(_ stamp: Double, now: Double, after: Double) -> Bool {
    stamp > after && now >= stamp && now - stamp < 0.18
  }

  private static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

  func snapshot(on display: Display) -> Capture? {
    let buffer: CVPixelBuffer? = lock.withLock {
      guard !closed else { return nil }
      if target?.id != display.id || target?.bounds != display.bounds {
        generation += 1
        let token = generation
        let previous = stream
        target = display
        stream = nil
        latest = nil
        queue.async { [weak self] in
          previous?.stopCapture { _ in }
          self?.connect(display, token: token)
        }
      }
      guard let (buffer, stamp) = latest, Self.usable(stamp, now: Self.now, after: afterAction) else { return nil }
      return buffer
    }
    return buffer.flatMap { encodePixelBufferJPEG($0, quality: 0.62) }
  }

  private func connect(_ display: Display, token: Int) {
    guard lock.withLock({ !closed && token == generation }) else { return }
    do {
      let content = try shareableContent(fresh: true)
      guard let monitor = content.displays.first(where: { $0.displayID == display.id }),
            let ownApp = content.applications.first(where: { $0.processID == getpid() }) else { return }
      // Exclude every Scuba window, including new cards that appear mid-session.
      let filter = SCContentFilter(display: monitor, excludingApplications: [ownApp], exceptingWindows: [])
      let config = SCStreamConfiguration()
      let scale = min(1, 1280 / max(display.bounds.width, display.bounds.height))
      config.width = Int((display.bounds.width * scale).rounded())
      config.height = Int((display.bounds.height * scale).rounded())
      config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
      config.queueDepth = 3
      config.pixelFormat = kCVPixelFormatType_32BGRA
      config.colorSpaceName = CGColorSpace.sRGB
      config.showsCursor = true
      let next = SCStream(filter: filter, configuration: config, delegate: self)
      try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
      guard lock.withLock({ !closed && generation == token }) else { return }
      next.startCapture { [weak self] error in
        guard let self, error == nil else { return }
        let installed = self.lock.withLock {
          guard !self.closed, self.generation == token else { return false }
          self.stream = next
          return true
        }
        if !installed { next.stopCapture { _ in } }
      }
    } catch {
      // The regular one-shot reader handles unavailable streaming and reports capture failures.
      return
    }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    lock.withLock {
      if stream === self.stream { self.stream = nil; latest = nil }
    }
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, sample.isValid,
          let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
          let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
          let buffer = sample.imageBuffer else { return }
    let stamp = sample.presentationTimeStamp.seconds
    lock.withLock {
      if stream === self.stream && stamp > afterAction { latest = (buffer, stamp) }
    }
  }

  func didAct() {
    lock.withLock { afterAction = Self.now; latest = nil }
  }

  func waitForUpdate() async {
    let deadline = lock.withLock { afterAction + 0.09 }
    while !Task.isCancelled && Self.now < deadline {
      if lock.withLock({ latest != nil }) { return }
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  func close() { reset(closing: true) }
  func pause() { reset(closing: false) }

  private func reset(closing: Bool) {
    let previous = lock.withLock {
      if closing { closed = true }
      generation += 1
      target = nil
      let previous = stream
      stream = nil
      latest = nil
      return previous
    }
    previous?.stopCapture { _ in }
  }
}
