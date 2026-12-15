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

  private var revision: UInt64 = 0
  private var observation = 0
  private var observer: Task<Void, Never>?
  private var index: WindowIndex?

  func startObserving() {
    lock.withLock {
      guard observer == nil, !closed else { return }
      let token = observation
      observer = Task.detached(priority: .utility) { [weak self] in
        var lastApp: pid_t?
        while !Task.isCancelled && self != nil {
          let revision = self?.currentRevision
          self?.indexFrontWindow(observation: token, lastApp: &lastApp)
          // Refresh promptly on a change, but limit AX work on moving video.
          for tick in 1...8 {
            try? await Task.sleep(for: .milliseconds(30))
            if Task.isCancelled || (tick >= 3 && self?.currentRevision != revision) { break }
          }
        }
      }
    }
  }

  private var currentRevision: UInt64 { lock.withLock { revision } }

  func observing(_ token: Int) -> Bool {
    lock.withLock { !closed && token == observation && observer != nil }
  }

  func observe(_ display: Display, observation token: Int) -> UInt64? {
    lock.withLock {
      guard !closed, token == observation, observer != nil else { return nil }
      select(display)
      return revision
    }
  }

  func publish(_ value: WindowIndex, observation token: Int) {
    lock.withLock {
      if !closed && token == observation && value.revision == revision { index = value }
    }
  }

  func contents(for window: AXUIElement, frame: CGRect?) -> CollectResult? {
    lock.withLock {
      guard let index, stream != nil,
            WindowIndex.usable(sameWindow: CFEqual(index.window, window), sameBounds: index.frame == frame,
                               changed: index.revision != revision,
                               age: ProcessInfo.processInfo.systemUptime - index.started) else { return nil }
      return index.contents
    }
  }

  static func usable(_ stamp: Double, now: Double, after: Double) -> Bool {
    stamp > after && now >= stamp && now - stamp < 0.18
  }

  private static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

  // Called with lock held. Starting an observation doesn't encode a JPEG.
  private func select(_ display: Display) {
    if target?.id != display.id || target?.bounds != display.bounds {
      generation += 1
      revision &+= 1
      index = nil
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
  }

  func snapshot(on display: Display) -> Capture? {
    let buffer: CVPixelBuffer? = lock.withLock {
      guard !closed else { return nil }
      select(display)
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
      if stream === self.stream && stamp > afterAction {
        latest = (buffer, stamp)
        revision &+= 1
        index = nil
      }
    }
  }

  func didAct() {
    lock.withLock { afterAction = Self.now; latest = nil; index = nil; revision &+= 1 }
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
      observer?.cancel()
      observer = nil
      observation += 1
      revision &+= 1
      index = nil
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
