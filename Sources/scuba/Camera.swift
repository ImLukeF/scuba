// The camera, for things on the desk instead of the screen: a page, a label, something the user holds up. Its picture
// shows on screen while they do, and one sharp photo goes with the engine's next look. Nothing is kept.
import AVFoundation
import AppKit

private final class CameraEye: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
  let session = AVCaptureSession()
  let ready = DispatchSemaphore(value: 0)
  /// How wide the picture is for its height.
  private(set) var shape: CGFloat = 16 / 9
  /// Gets each picture as it comes, with any card number already blurred.
  var show: ((CGImage) -> Void)?
  private let queue = DispatchQueue(label: "scuba.camera", qos: .userInitiated)
  private let reader = DispatchQueue(label: "scuba.camera.reader", qos: .userInitiated)
  private var reading = false
  private var cards: (boxes: [CGRect], at: TimeInterval) = ([], 0)
  private let context = CIContext()
  private var started: TimeInterval?
  private var last: (light: [UInt8], at: TimeInterval)?
  private var stillSince: TimeInterval?
  private var best: (image: CGImage, sharpness: Int)?
  private let lock = NSLock()

  /// The sharpest picture, read carefully for card numbers first.
  func photo() -> CGImage? {
    guard let image = lock.withLock({ best?.image }) else { return nil }
    let picture = CIImage(cgImage: image)
    let boxes = cardNumbers(in: picture, carefully: true) + cardNumbers(in: picture, carefully: false)
    return boxes.isEmpty ? image : context.createCGImage(picture.blurring(boxes), from: picture.extent)
  }

  /// A quick read of every picture, and a careful one of as many as there's time for.
  private func cardNumbersNow(in picture: CIImage, at now: TimeInterval) -> [CGRect] {
    if !lock.withLock({ reading }) {
      lock.withLock { reading = true }
      reader.async { [self] in
        let found = cardNumbers(in: picture, carefully: true)
        lock.withLock {
          if !found.isEmpty { cards = (found, CACurrentMediaTime()) }
          reading = false
        }
      }
    }
    let quick = cardNumbers(in: picture, carefully: false)
    return lock.withLock {
      let known = now - cards.at < 0.5 ? cards.boxes : []
      if !quick.isEmpty { cards = (quick, now) }
      return quick + known
    }
  }

  func connect() throws {
    guard let camera = AVCaptureDevice.default(for: .video) else { throw fail("This Mac has no camera connected.") }
    let input = try AVCaptureDeviceInput(device: camera)
    let output = AVCaptureVideoDataOutput()
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    output.alwaysDiscardsLateVideoFrames = true
    output.setSampleBufferDelegate(self, queue: queue)
    session.sessionPreset = .high
    guard session.canAddInput(input), session.canAddOutput(output) else { throw fail("The camera is busy.") }
    session.addInput(input)
    session.addOutput(output)
    // Writing has to read the right way round, so the picture is never flipped like a mirror.
    if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
      connection.automaticallyAdjustsVideoMirroring = false
      connection.isVideoMirrored = false
    }
    let size = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription)
    if size.width > 0, size.height > 0 { shape = CGFloat(size.width) / CGFloat(size.height) }
  }

  func start() { session.startRunning() }

  func stop() { session.stopRunning() }

  /// How light a coarse grid of the picture is, and how much detail runs along it.
  private func look(_ image: CVPixelBuffer) -> (light: [UInt8], sharpness: Int) {
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return ([], 0) }
    let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image), row = CVPixelBufferGetBytesPerRow(image)
    var light: [UInt8] = [], sharpness = 0
    for y in stride(from: 0, to: height, by: height / 36) {
      for x in stride(from: 0, to: width - 2, by: width / 64) { light.append(base[y * row + x * 4 + 1]) }
      for x in stride(from: 0, to: width - 2, by: 2) {
        sharpness += abs(Int(base[y * row + x * 4 + 1]) - Int(base[y * row + (x + 2) * 4 + 1]))
      }
    }
    return (light, sharpness)
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard let pixels = buffer.imageBuffer else { return }
    let now = CACurrentMediaTime()
    let picture = CIImage(cvPixelBuffer: pixels)
    if let image = context.createCGImage(picture.blurring(cardNumbersNow(in: picture, at: now)), from: picture.extent) { show?(image) }
    if started == nil { started = now }
    if let last, now - last.at < 0.15 { return }
    let (light, sharpness) = look(pixels)
    let moved = last.map { zip($0.light, light).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / max(1, light.count) }
    last = (light, now)
    // The first pictures are dark and blurred, and it takes a moment to line something up.
    guard now - started! > 2.5 else { return }
    if moved ?? 99 > 6 {
      stillSince = nil
      lock.withLock { best = nil }
    } else if stillSince == nil { stillSince = now }
    if lock.withLock({ best.map { sharpness > $0.sharpness } ?? true }),
      let image = context.createCGImage(picture, from: picture.extent) {
      lock.withLock { best = (image, sharpness) }
    }
    if let stillSince, now - stillSince > 1 { ready.signal() }
  }
}

/// Asks for the camera or microphone the first time. The user needs their mouse to answer, so moving it isn't taking over.
func allow(_ kind: AVMediaType, called name: String, pane: String) throws {
  if AVCaptureDevice.authorizationStatus(for: kind) == .notDetermined {
    endActionWindow()
    defer { beginActionWindow() }
    let answered = DispatchSemaphore(value: 0)
    AVCaptureDevice.requestAccess(for: kind) { _ in answered.signal() }
    _ = answered.wait(timeout: .now() + 60)
    // Their hand is still moving away from the button.
    usleep(700_000)
  }
  guard AVCaptureDevice.authorizationStatus(for: kind) == .authorized else {
    throw fail("Scuba isn't allowed to use the \(name). The user can allow it in System Settings › Privacy & Security › \(pane).")
  }
}

/// Shows the camera, waits for what's in front of it to be held still, and takes its picture for the engine's next look.
func seeCamera() throws -> String {
  try allow(.video, called: "camera", pane: "Camera")
  // Reaching for the mouse while holding something up isn't taking over; pressing Escape twice still stops it.
  endActionWindow()
  defer { beginActionWindow() }
  let eye = CameraEye()
  try eye.connect()
  let frame = onMain { MainActor.assumeIsolated { Viewfinder(shape: eye.shape) } }
  eye.show = { image in DispatchQueue.main.async { frame.show(image) } }
  eye.start()
  _ = hold(20, until: eye.ready)
  eye.stop()
  let photo = isTakeoverTripped() ? nil : eye.photo()
  DispatchQueue.main.async { frame.close(showing: photo) }
  if isTakeoverTripped() { throw fail("Stopped: You took control.") }
  guard let photo else { throw fail("The camera didn't give a picture.") }
  let scale = min(1, 1568 / CGFloat(max(photo.width, photo.height)))
  let size = CGSize(width: CGFloat(photo.width) * scale, height: CGFloat(photo.height) * scale)
  let small = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
  small?.interpolationQuality = .high
  small?.draw(photo, in: CGRect(origin: .zero, size: size))
  ExtraPictures.shared.add(try encoded(small?.makeImage() ?? photo, as: .jpeg, quality: 0.8), "what the camera saw just now")
  return "looked"
}

/// The camera's picture, big enough to line up a shot: all of what Scuba will see, the same way round.
@MainActor
private final class Viewfinder {
  private let panel: AnnotationPanel
  private let picture = CALayer()

  init(shape: CGFloat) {
    let area = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame ?? .zero
    let width = min(area.width * 0.6, area.height * 0.7 * shape)
    let size = NSSize(width: width.rounded(), height: (width / shape).rounded())
    panel = AnnotationPanel(shadow: true)
    picture.contentsGravity = .resizeAspect
    picture.backgroundColor = .black
    picture.borderColor = .white
    picture.cornerRadius = 18
    picture.masksToBounds = true
    let view = NSView(frame: NSRect(origin: .zero, size: size))
    view.layer = picture
    view.wantsLayer = true
    panel.contentView = view
    panel.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height), display: true)
    panel.orderFrontRegardless()
    noteViewfinder(panel.windowNumber)
  }

  func show(_ image: CGImage) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    picture.contents = image
    CATransaction.commit()
  }

  /// Holds on the photo for a moment, so the user sees what was taken.
  func close(showing photo: CGImage?) {
    if let photo {
      show(photo)
      picture.borderWidth = 4
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + (photo == nil ? 0 : 0.7)) { [self] in
      panel.orderOut(nil)
      noteViewfinder(nil)
    }
  }
}
