// Seeing the screen change, frame by frame. `Pulse` tells a task the moment the screen reacts and goes still. `watch` records what changed for a while and shows it in the engine's next
// look; `wait_for_change` returns the moment part of the screen changes. Both stream the screen at up to 120 frames a
// second.
import AppKit
import ScreenCaptureKit

/// One frame of a watched part of the screen: packed BGRA pixels, and when it arrived.
struct Frame {
  let pixels: [UInt8]
  let width: Int
  let height: Int
  let at: TimeInterval
}

/// Whether two frames look different: a few sampled pixels changed clearly.
func changed(_ a: Frame, _ b: Frame, step: Int = 2) -> Bool {
  guard a.width == b.width, a.height == b.height else { return true }
  var count = 0
  a.pixels.withUnsafeBufferPointer { first in
    b.pixels.withUnsafeBufferPointer { second in
      for y in stride(from: 0, to: a.height, by: step) {
        let row = y * a.width * 4
        for x in stride(from: 0, to: a.width, by: step) {
          let i = row + x * 4
          let change = max(abs(Int(first[i]) - Int(second[i])), abs(Int(first[i + 1]) - Int(second[i + 1])),
                           abs(Int(first[i + 2]) - Int(second[i + 2])))
          if change > 40 { count += 1 }
          if count >= 4 { return }
        }
      }
    }
  }
  return count >= 4
}

/// The patches of the picture, `patch` pixels square, that look different between two frames.
func changedPatches(_ a: Frame, _ b: Frame, patch: Int = 20) -> Set<Int> {
  guard a.width == b.width, a.height == b.height else { return [] }
  let columns = (a.width + patch - 1) / patch
  var counts = [Int](repeating: 0, count: columns * ((a.height + patch - 1) / patch))
  a.pixels.withUnsafeBufferPointer { first in
    b.pixels.withUnsafeBufferPointer { second in
      for y in 0..<a.height {
        let row = y * a.width * 4, patches = y / patch * columns
        for x in 0..<a.width {
          let i = row + x * 4
          if abs(Int(first[i + 1]) - Int(second[i + 1])) > 30 || abs(Int(first[i]) - Int(second[i])) > 40
            || abs(Int(first[i + 2]) - Int(second[i + 2])) > 40 { counts[patches + x / patch] += 1 }
        }
      }
    }
  }
  return Set(counts.indices.filter { counts[$0] >= 2 })
}

/// Streams part of the screen, handing each new frame to `handle` on its own queue.
final class ScreenWatcher: NSObject, SCStreamOutput, @unchecked Sendable {
  private let stream: SCStream
  private let queue = DispatchQueue(label: "scuba.watch", qos: .userInteractive)
  private let handle: (Frame) -> Void

  init(area wanted: CGRect, maxSide: Int, rate: CMTimeScale = 120, handle: @escaping (Frame) -> Void) throws {
    guard let target = display(containing: CGPoint(x: wanted.midX, y: wanted.midY), in: displays()) else {
      throw fail("That part of the screen isn't on a display.")
    }
    // Scuba's own windows (its pill, notes and highlights) come and go while watching, so all of Scuba is left out.
    var content = try shareableContent(fresh: false)
    if !content.applications.contains(where: { $0.processID == getpid() }) { content = try shareableContent(fresh: true) }
    guard let scDisplay = content.displays.first(where: { $0.displayID == target.id }) else { throw fail("That display isn't available.") }
    let me = content.applications.filter { $0.processID == getpid() }
    let filter = SCContentFilter(display: scDisplay, excludingApplications: me, exceptingWindows: [])
    let clipped = wanted.intersection(target.bounds)
    guard clipped.width >= 1, clipped.height >= 1 else { throw fail("That part of the screen is off the display.") }
    let scale = min(CGFloat(filter.pointPixelScale), CGFloat(maxSide) / max(clipped.width, clipped.height))
    let configuration = SCStreamConfiguration()
    configuration.sourceRect = clipped.offsetBy(dx: -target.bounds.minX, dy: -target.bounds.minY)
    configuration.width = max(1, Int((clipped.width * scale).rounded()))
    configuration.height = max(1, Int((clipped.height * scale).rounded()))
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: rate)
    configuration.queueDepth = 6
    configuration.showsCursor = false
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.colorSpaceName = CGColorSpace.sRGB
    stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
    self.handle = handle
    super.init()
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    let started = DispatchSemaphore(value: 0)
    var problem: Error?
    stream.startCapture { error in
      problem = error
      started.signal()
    }
    if started.wait(timeout: .now() + 3) == .timedOut { throw fail("Watching the screen didn't start in time.") }
    if let problem { throw fail("Couldn't watch the screen: \(problem.localizedDescription)") }
  }

  func stop() {
    let stopped = DispatchSemaphore(value: 0)
    stream.stopCapture { _ in stopped.signal() }
    _ = stopped.wait(timeout: .now() + 1)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen,
      let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
      let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
      let image = buffer.imageBuffer else { return }
    let at = CACurrentMediaTime()
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(image) else { return }
    let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
    let rowBytes = CVPixelBufferGetBytesPerRow(image)
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    pixels.withUnsafeMutableBytes { out in
      for y in 0..<height {
        memcpy(out.baseAddress! + y * width * 4, base + y * rowBytes, width * 4)
      }
    }
    handle(Frame(pixels: pixels, width: width, height: height, at: at))
  }
}

/// The part of the screen an action names in screenshot pixels (x, y, w, h), or the whole screen it last looked at.
private func watchedArea(_ action: [String: Any]) throws -> CGRect {
  guard let shot = currentLastShot() else { throw fail("Look at the screen first, so Scuba knows where to watch.") }
  let number = { (key: String) in (action[key] as? NSNumber)?.doubleValue }
  guard let x = number("x"), let y = number("y"), let w = number("w"), let h = number("h"), w > 0, h > 0 else {
    return shot.display
  }
  let from = try toScreen(x, y), to = try toScreen(x + w, y + h)
  return CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y)
}

private func seconds(_ action: [String: Any], default value: Double, most: Double) -> Double {
  min(max((action["seconds"] as? NSNumber)?.doubleValue ?? value, 0.2), most)
}

/// Waits up to `limit` seconds for `ready`, giving up early if the user takes over.
private func hold(_ limit: Double, until ready: DispatchSemaphore) -> Bool {
  let end = Date().addingTimeInterval(limit)
  while Date() < end {
    if isTakeoverTripped() { return false }
    if ready.wait(timeout: .now() + 0.02) == .success { return true }
  }
  return false
}

/// Records what changes for a while; the frames go to the engine's next look.
func watch(_ action: [String: Any]) throws -> String {
  let limit = seconds(action, default: 5, most: 20)
  let lock = NSLock()
  var kept: [Frame] = []
  let watcher = try ScreenWatcher(area: watchedArea(action), maxSide: 480) { frame in
    lock.withLock {
      if let last = kept.last, !changed(last, frame) { return }
      if kept.count < 120 { kept.append(frame) }
    }
  }
  let start = CACurrentMediaTime()
  _ = hold(limit, until: DispatchSemaphore(value: 0))
  watcher.stop()
  let frames = lock.withLock { kept }
  Watched.shared.keep(frames, since: start)
  return "Watched \(String(format: "%.1f", limit))s and saw \(frames.count) different frames; they're in the next picture."
}

/// Waits for part of the screen to change, once it has settled after whatever came before.
func waitForChange(_ action: [String: Any]) throws -> String {
  let limit = seconds(action, default: 10, most: 30)
  let lock = NSLock()
  var latest: Frame?
  var base: Frame?
  var changedAt: TimeInterval?
  let ready = DispatchSemaphore(value: 0)
  let watcher = try ScreenWatcher(area: watchedArea(action), maxSide: 640) { frame in
    lock.withLock {
      latest = frame
      guard changedAt == nil, let first = base, changed(first, frame) else { return }
      changedAt = frame.at
      ready.signal()
    }
  }
  defer { watcher.stop() }
  // The screen is still showing the last action until no new frame has come for a moment.
  let settleBy = CACurrentMediaTime() + 1
  while CACurrentMediaTime() < settleBy {
    usleep(10_000)
    let quiet = lock.withLock { latest.map { CACurrentMediaTime() - $0.at > 0.1 } ?? false }
    if quiet { break }
  }
  let start = CACurrentMediaTime()
  lock.withLock { base = latest }
  guard hold(limit, until: ready), let at = lock.withLock({ changedAt }) else {
    if isTakeoverTripped() { throw fail("Stopped: You took control.") }
    return "Nothing changed there in \(String(format: "%.1f", limit))s."
  }
  return "Changed after \(Int((at - start) * 1000))ms."
}

/// Follows one display through a task, so the next look comes as soon as the screen has reacted and gone still, and a
/// click that did nothing is noticed. Whatever was already moving before Scuba acted (a spinner, a video) is ignored.
final class Pulse: @unchecked Sendable {
  /// The running task's.
  static var current: Pulse? { stateLock.withLock { running } }
  private static var running: Pulse?
  private let lock = NSLock()
  private var watcher: ScreenWatcher?
  private var ended = false
  private var previous: Frame?
  private var changed: TimeInterval = 0
  /// When Scuba last did something, or nil while it's only looking.
  private var acted: TimeInterval?
  /// How often each patch changed by itself since the last look.
  private var restless: [Int: Int] = [:]

  init(_ area: CGRect) {
    stateLock.withLock { Self.running = self }
    DispatchQueue.global(qos: .userInteractive).async { [self] in
      let made = try? ScreenWatcher(area: area, maxSide: 640, rate: 60) { [weak self] in self?.see($0) }
      let late = lock.withLock {
        if !ended { watcher = made }
        return ended
      }
      if late { made?.stop() }
    }
  }

  private func see(_ frame: Frame) {
    let before: Frame? = lock.withLock {
      defer { previous = frame }
      return previous
    }
    guard let before else { return }
    let patches = changedPatches(before, frame)
    guard !patches.isEmpty else { return }
    lock.withLock {
      if acted == nil { for patch in patches { restless[patch, default: 0] += 1 } }
      else if patches.contains(where: { restless[$0, default: 0] < 3 }) { changed = frame.at }
    }
  }

  /// Scuba is looking, so what moves from here moves by itself.
  func rest() { lock.withLock { acted = nil; restless = [:] } }

  func end() {
    stateLock.withLock { if Self.running === self { Self.running = nil } }
    let running: ScreenWatcher? = lock.withLock {
      ended = true
      defer { watcher = nil }
      return watcher
    }
    if let running { DispatchQueue.global().async { running.stop() } }
  }

  /// Something is about to be done, and the screen should react.
  func act() { lock.withLock { acted = CACurrentMediaTime() } }

  /// Whether nothing has changed for this long since the last thing done, so nothing more is coming.
  func still(for seconds: TimeInterval) -> Bool {
    lock.withLock { watcher != nil && CACurrentMediaTime() - max(changed, acted ?? 0) > seconds }
  }

  /// Waits for the screen to react to the last thing done, then for it to hold still. False when it never reacted.
  func settle(atMost longest: Double = 1) -> Bool {
    guard lock.withLock({ watcher != nil }) else {
      usleep(UInt32(min(longest, 0.15) * 1_000_000))
      return true
    }
    let from = CACurrentMediaTime()
    while !isTakeoverTripped() {
      let now = CACurrentMediaTime()
      let (changed, start) = lock.withLock { (changed, acted ?? 0) }
      if changed < start {
        if now - max(from, start) > min(longest, 0.6) { return false }
      } else if now - changed > 0.12 || now - from > longest {
        return true
      }
      usleep(8_000)
    }
    return true
  }
}

/// The frames the last `watch` saw, waiting for the engine's next look.
final class Watched: @unchecked Sendable {
  static let shared = Watched()
  private let lock = NSLock()
  private var sheet: (jpeg: Data, count: Int)?

  func keep(_ frames: [Frame], since start: TimeInterval) {
    let made = contactSheet(frames, since: start)
    lock.withLock { sheet = made.map { ($0, frames.count) } }
  }

  var waiting: Bool { lock.withLock { sheet != nil } }

  /// Takes the waiting picture, if there is one.
  func take() -> (jpeg: Data, count: Int)? {
    lock.withLock {
      defer { sheet = nil }
      return sheet
    }
  }
}

/// The frames in a grid, in order, each with its time since watching began. At most 36; past that, evenly spread.
func contactSheet(_ all: [Frame], since start: TimeInterval) -> Data? {
  guard let first = all.first else { return nil }
  let frames = all.count <= 36 ? all : (0..<36).map { all[$0 * (all.count - 1) / 35] }
  let columns = min(frames.count, frames.count <= 4 ? frames.count : frames.count <= 9 ? 3 : frames.count <= 16 ? 4 : 6)
  let rows = (frames.count + columns - 1) / columns
  let tileScale = min(1, 1600 / CGFloat(columns * first.width))
  let tile = CGSize(width: CGFloat(first.width) * tileScale, height: CGFloat(first.height) * tileScale)
  let label: CGFloat = 22
  let width = Int(tile.width) * columns, height = Int(tile.height + label) * rows
  guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
  else { return nil }
  context.setFillColor(CGColor(gray: 0.12, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  let graphics = NSGraphicsContext(cgContext: context, flipped: false)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = graphics
  let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white]
  for (index, frame) in frames.enumerated() {
    let column = index % columns, row = index / columns
    let x = CGFloat(column) * tile.width
    let top = CGFloat(height) - CGFloat(row) * (tile.height + label)
    if let image = cgImage(frame) {
      context.draw(image, in: CGRect(x: x, y: top - label - tile.height, width: tile.width, height: tile.height))
    }
    ("\(index + 1) · +\(String(format: "%.2f", max(0, frame.at - start)))s" as NSString)
      .draw(at: CGPoint(x: x + 6, y: top - label + 3), withAttributes: attributes)
  }
  NSGraphicsContext.restoreGraphicsState()
  guard let sheet = context.makeImage() else { return nil }
  return NSBitmapImageRep(cgImage: sheet).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
}

private func cgImage(_ frame: Frame) -> CGImage? {
  guard let provider = CGDataProvider(data: Data(frame.pixels) as CFData) else { return nil }
  return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: frame.width * 4,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}
