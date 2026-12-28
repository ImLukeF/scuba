// Pictures: the extra ones the engine sees beside the screenshot, and the ones it takes for the user.
import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Pictures waiting to go with the engine's next look, each with what it shows.
final class ExtraPictures: @unchecked Sendable {
  static let shared = ExtraPictures()
  private let lock = NSLock()
  private var pictures: [(jpeg: Data, shows: String)] = []

  func add(_ jpeg: Data, _ shows: String) { lock.withLock { pictures.append((jpeg, shows)) } }
  var waiting: Bool { lock.withLock { !pictures.isEmpty } }

  func take() -> [(jpeg: Data, shows: String)] {
    lock.withLock {
      defer { pictures = [] }
      return pictures
    }
  }
}

func encoded(_ image: CGImage, as type: UTType, quality: Double = 1) throws -> Data {
  let data = NSMutableData()
  guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw fail("Couldn't encode the picture.") }
  CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
  guard CGImageDestinationFinalize(destination) else { throw fail("Couldn't encode the picture.") }
  return data as Data
}

/// What to capture for a part of the screen, and how big the result is.
func captureSetup(_ region: Region, maxSide: Int, exclude: Set<CGWindowID>) throws -> (SCContentFilter, SCStreamConfiguration) {
  guard let target = display(containing: CGPoint(x: region.midX, y: region.midY), in: displays()) else { throw fail("That part of the screen isn't on a display.") }
  let exclude = exclude.union(hiddenWindows())
  var content = try shareableContent(fresh: false)
  if !exclude.isSubset(of: Set(content.windows.map(\.windowID))) { content = try shareableContent(fresh: true) }
  guard let scDisplay = content.displays.first(where: { $0.displayID == target.id }) else { throw fail("That display isn't available.") }
  let filter = SCContentFilter(display: scDisplay, excludingWindows: content.windows.filter { exclude.contains($0.windowID) })
  let local = region.intersection(target.bounds).offsetBy(dx: -target.bounds.minX, dy: -target.bounds.minY)
  guard local.width >= 1, local.height >= 1 else { throw fail("That part of the screen is off the display.") }
  let scale = min(CGFloat(filter.pointPixelScale), CGFloat(maxSide) / max(local.width, local.height))
  let configuration = SCStreamConfiguration()
  configuration.sourceRect = local
  configuration.width = max(1, Int((local.width * scale).rounded()))
  configuration.height = max(1, Int((local.height * scale).rounded()))
  configuration.showsCursor = false
  configuration.pixelFormat = kCVPixelFormatType_32BGRA
  configuration.colorSpaceName = CGColorSpace.sRGB
  return (filter, configuration)
}

func captureImage(_ region: Region, maxSide: Int, exclude: Set<CGWindowID>) throws -> CGImage {
  let (filter, configuration) = try captureSetup(region, maxSide: maxSide, exclude: exclude)
  let done = DispatchSemaphore(value: 0)
  var image: CGImage?
  var problem: Error?
  SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { picture, error in
    image = picture
    problem = error
    done.signal()
  }
  if done.wait(timeout: .now() + 3) == .timedOut { throw fail("The screen capture timed out.") }
  guard let image else { throw fail(problem?.localizedDescription ?? "The screen couldn't be captured.") }
  return image
}

func captureRegion(_ region: Region, maxSide: Int, quality: Double, exclude: Set<CGWindowID>) throws -> Capture {
  let image = try captureImage(region, maxSide: maxSide, exclude: exclude)
  return Capture(jpeg: try encoded(image, as: .jpeg, quality: quality), width: image.width, height: image.height)
}

/// The part of the screen an action names: x, y, w and h in the last screenshot, a control, the front window, or
/// everything that was in the screenshot.
func area(_ action: [String: Any]) throws -> Region {
  guard let shot = currentLastShot() else { throw fail("Look at the screen first, so Scuba knows where that is.") }
  if action["ref"] != nil {
    let ref = try lookup(action["ref"])
    return axFrame(ref.element) ?? ref.frame
  }
  if action["window"] as? Bool == true {
    guard let frame = frontmost().flatMap({ mainWindow(of: $0.processIdentifier) }).flatMap(axFrame) else { throw fail("There's no window in front.") }
    return frame
  }
  let number = { (key: String) in (action[key] as? NSNumber)?.doubleValue }
  guard let x = number("x"), let y = number("y"), let w = number("w"), let h = number("h"), w > 0, h > 0 else { return shot.display }
  let from = try toScreen(x, y), to = try toScreen(x + w, y + h)
  return CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y).intersection(shot.display)
}

/// Where to save something new: the path given, with the right ending, and never over a file that's already there.
func freshFile(_ path: String, ending: String) throws -> URL {
  var url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
  if url.pathExtension.lowercased() != ending { url.appendPathExtension(ending) }
  let folder = url.deletingLastPathComponent(), name = url.deletingPathExtension().lastPathComponent
  guard FileManager.default.fileExists(atPath: folder.path) else { throw fail("There's no folder at \(folder.path).") }
  var number = 2
  while FileManager.default.fileExists(atPath: url.path) {
    url = folder.appendingPathComponent("\(name) \(number).\(ending)")
    number += 1
  }
  return url
}

/// Windows that are never in a picture taken for the user. Notes and highlights are: they asked for those.
func controlWindows() -> Set<CGWindowID> {
  Set([overlayPillID().map { CGWindowID($0) }, currentHudState().id].compactMap { $0 }.filter { $0 != 0 })
}

/// Takes a full-sharpness picture of part of the screen, onto the clipboard or into a file.
func snap(_ action: [String: Any]) throws -> String {
  let png = try encoded(try captureImage(try area(action), maxSide: .max, exclude: controlWindows()), as: .png)
  guard let path = action["path"] as? String else {
    let board = NSPasteboard.general
    board.clearContents()
    board.setData(png, forType: .png)
    return "copied"
  }
  let file = try freshFile(path, ending: "png")
  try png.write(to: file, options: .withoutOverwriting)
  return "saved \(file.path)"
}

@available(macOS 15.0, *)
private final class RecordingEnd: NSObject, SCRecordingOutputDelegate, @unchecked Sendable {
  let done = DispatchSemaphore(value: 0)
  let started = DispatchSemaphore(value: 0)
  var problem: Error?
  func recordingOutputDidStartRecording(_ output: SCRecordingOutput) { started.signal() }
  func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) { done.signal() }
  func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) {
    problem = error
    started.signal()
    done.signal()
  }
}

/// Records part of the screen for some seconds, onto the clipboard as a file or to where it's asked for.
func record(_ action: [String: Any]) throws -> String {
  guard #available(macOS 15.0, *) else { throw fail("Recording the screen needs macOS 15 or later.") }
  let seconds = min(max((action["seconds"] as? NSNumber)?.doubleValue ?? 5, 1), 300)
  let file = try freshFile(action["path"] as? String ?? NSTemporaryDirectory() + "Screen Recording", ending: "mp4")
  let (filter, configuration) = try captureSetup(try area(action), maxSide: 2560, exclude: controlWindows())
  // Video needs even sides.
  configuration.width &= ~1
  configuration.height &= ~1
  configuration.showsCursor = true
  configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
  let end = RecordingEnd()
  let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
  let options = SCRecordingOutputConfiguration()
  options.outputURL = file
  options.outputFileType = .mp4
  try stream.addRecordingOutput(SCRecordingOutput(configuration: options, delegate: end))
  stream.startCapture { error in
    guard let error else { return }
    end.problem = error
    end.started.signal()
  }
  if end.started.wait(timeout: .now() + 4) == .timedOut { throw fail("The recording didn't start.") }
  if let problem = end.problem { throw fail("Couldn't record the screen: \(problem.localizedDescription)") }
  _ = hold(seconds, until: DispatchSemaphore(value: 0))
  stream.stopCapture { _ in }
  if end.done.wait(timeout: .now() + 10) == .timedOut { throw fail("The recording didn't finish saving.") }
  if let problem = end.problem { throw fail("Couldn't record the screen: \(problem.localizedDescription)") }
  if action["path"] == nil {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([file as NSURL])
    return "copied"
  }
  return "saved \(file.path)"
}
