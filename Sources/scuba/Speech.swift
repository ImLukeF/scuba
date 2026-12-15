// Listening: Apple's speech recognition, on the Mac when it can be, showing words as you say them. It stops by
// itself once you've been quiet for a moment.
import AVFoundation
import Speech

final class Listener {
  private let engine = AVAudioEngine()
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var quietTimer: Timer?
  private var session: UUID?
  private var latest = ""
  var onWords: ((String) -> Void)?
  var onEnd: ((String) -> Void)?
  var onProblem: ((String) -> Void)?

  static func ask(_ done: @escaping (Bool) -> Void) {
    SFSpeechRecognizer.requestAuthorization { status in
      guard status == .authorized else { return DispatchQueue.main.async { done(false) } }
      AVCaptureDevice.requestAccess(for: .audio) { granted in DispatchQueue.main.async { done(granted) } }
    }
  }

  func start() {
    cancel()
    let id = UUID()
    session = id
    latest = ""
    Listener.ask { [weak self] granted in
      guard let self, self.session == id else { return }
      guard granted else { self.onProblem?("Allow Scuba to use the microphone and speech recognition, or just type."); return }
      self.begin()
    }
  }

  private func begin() {
    guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
      onProblem?("Speech recognition isn't available right now. Type instead."); return
    }
    guard let id = session else { return }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
    request.addsPunctuation = true
    self.request = request
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
    engine.prepare()
    do {
      try engine.start()
    } catch {
      onProblem?("The microphone couldn't start."); return
    }
    task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      DispatchQueue.main.async {
        guard let self, self.session == id else { return }
        if let result {
          self.latest = result.bestTranscription.formattedString
          self.onWords?(self.latest)
          self.waitForQuiet()
          if result.isFinal { self.stop() }
        } else if error != nil {
          self.stop()
        }
      }
    }
  }

  private func waitForQuiet() {
    quietTimer?.invalidate()
    quietTimer = Timer.scheduledTimer(withTimeInterval: 1.3, repeats: false) { [weak self] _ in self?.stop() }
  }

  /// Stops listening and hands over what was said.
  func stop() {
    guard session != nil else { return }
    session = nil
    quietTimer?.invalidate()
    quietTimer = nil
    if engine.isRunning { engine.stop() }
    if request != nil { engine.inputNode.removeTap(onBus: 0) }
    request?.endAudio()
    task?.cancel()
    task = nil
    request = nil
    onEnd?(latest)
  }

  /// Stops listening and throws away what was said.
  func cancel() {
    let handler = onEnd
    onEnd = nil
    stop()
    onEnd = handler
  }
}
