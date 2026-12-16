// Waiting for a sound, with the few hundred kinds macOS can tell apart: a finger snap, a clap, a doorbell. It listens
// on this Mac, only while it waits, and keeps nothing.
import AVFoundation
import SoundAnalysis

private final class SoundEar: NSObject, SNResultsObserving, @unchecked Sendable {
  let heard = DispatchSemaphore(value: 0)
  private let wanted: String
  init(_ wanted: String) { self.wanted = wanted }

  func request(_ request: SNRequest, didProduce result: SNResult) {
    guard let result = result as? SNClassificationResult,
      let sound = result.classification(forIdentifier: wanted), sound.confidence > 0.6 else { return }
    heard.signal()
  }
}

/// Waits until the microphone hears a kind of sound.
func waitForSound(_ action: [String: Any]) throws -> String {
  let sound = (action["sound"] as? String ?? "").lowercased().replacingOccurrences(of: " ", with: "_")
  let limit = min(max((action["seconds"] as? NSNumber)?.doubleValue ?? 60, 1), 600)
  let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
  guard request.knownClassifications.contains(sound) else {
    throw fail("Scuba can't tell that sound. It knows: \(request.knownClassifications.joined(separator: ", ")).")
  }
  // Short, overlapping windows, so a quick sound is caught soon after it's made.
  request.windowDuration = CMTime(seconds: 0.5, preferredTimescale: 48_000)
  request.overlapFactor = 0.75
  if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
    let answered = DispatchSemaphore(value: 0)
    AVCaptureDevice.requestAccess(for: .audio) { _ in answered.signal() }
    _ = hold(60, until: answered)
  }
  guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
    throw fail("Scuba isn't allowed to use the microphone. The user can allow it in System Settings › Privacy & Security › Microphone.")
  }
  let engine = AVAudioEngine()
  let format = engine.inputNode.outputFormat(forBus: 0)
  guard format.sampleRate > 0 else { throw fail("This Mac has no microphone connected.") }
  let analyzer = SNAudioStreamAnalyzer(format: format)
  let ear = SoundEar(sound)
  try analyzer.add(request, withObserver: ear)
  let queue = DispatchQueue(label: "scuba.sound")
  engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, time in
    queue.async { analyzer.analyze(buffer, atAudioFramePosition: time.sampleTime) }
  }
  try engine.start()
  defer {
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
  }
  guard hold(limit, until: ear.heard) else {
    throw fail(isTakeoverTripped() ? "Stopped: You took control." : "No \(sound) in \(Int(limit)) seconds.")
  }
  return "heard"
}
