import AVFoundation
import Speech

@MainActor
protocol VoiceInput: AnyObject {
  var onWords: ((String) -> Void)? { get set }
  var onEnd: ((String) -> Void)? { get set }
  var onProblem: ((String) -> Void)? { get set }
  func start()
  func finishPhrase()
  func cancel()
}

/// The audio tap stays attached between phrases. A new recognizer request receives
/// the next buffers before the preceding phrase is handed to the task runner.
private final class AudioFeed: @unchecked Sendable {
  private let lock = NSLock()
  private var request: SFSpeechAudioBufferRecognitionRequest?

  func switchTo(_ next: SFSpeechAudioBufferRecognitionRequest?) {
    lock.withLock {
      request?.endAudio()
      request = next
    }
  }

  func append(_ audio: AVAudioPCMBuffer) {
    lock.withLock { request?.append(audio) }
  }
}

@MainActor
final class Listener: VoiceInput {
  static let quietInterval: TimeInterval = 0.65
  private let engine = AVAudioEngine()
  private let feed = AudioFeed()
  private var recognizer: SFSpeechRecognizer?
  private var task: SFSpeechRecognitionTask?
  private var quietTimer: Timer?
  private var generation = 0
  private var tapped = false
  private var latest = ""
  var onWords: ((String) -> Void)?
  var onEnd: ((String) -> Void)?
  var onProblem: ((String) -> Void)?

  func start() {
    cancel()
    let id = generation
    SFSpeechRecognizer.requestAuthorization { [weak self] status in
      DispatchQueue.main.async {
        guard let self, self.generation == id else { return }
        guard status == .authorized else { self.problem("Allow speech recognition or type instead."); return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
          DispatchQueue.main.async {
            guard let self, self.generation == id else { return }
            guard granted else { self.problem("Allow microphone access or type instead."); return }
            self.begin()
          }
        }
      }
    }
  }

  private func begin() {
    guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
      problem("Speech recognition isn't available. Type instead.")
      return
    }
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      problem("No microphone is available. Type instead.")
      return
    }
    self.recognizer = recognizer
    nextPhrase()
    let audio = feed
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in audio.append(buffer) }
    tapped = true
    engine.prepare()
    do { try engine.start() } catch { problem("The microphone couldn't start.") }
  }

  private func nextPhrase() {
    guard let recognizer else { return }
    generation += 1
    let id = generation
    quietTimer?.invalidate()
    latest = ""
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
    request.addsPunctuation = true
    feed.switchTo(request)
    task?.cancel()
    task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      DispatchQueue.main.async {
        guard let self, self.generation == id else { return }
        if let result {
          let words = result.bestTranscription.formattedString
          if words != self.latest {
            self.latest = words
            self.onWords?(words)
            self.quietTimer?.invalidate()
            self.quietTimer = Timer.scheduledTimer(withTimeInterval: Self.quietInterval, repeats: false) { [weak self] _ in
              Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.finishPhrase()
              }
            }
          }
          if result.isFinal {
            if words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.nextPhrase() }
            else { self.finishPhrase() }
          }
        } else if let error {
          // Apple's recognizer can expire a silent utterance before the session timeout.
          if (error as NSError).domain == "kAFAssistantErrorDomain", (error as NSError).code == 1110, self.latest.isEmpty {
            self.nextPhrase()
          } else {
            self.problem(error.localizedDescription)
          }
        }
      }
    }
  }

  func finishPhrase() {
    let text = latest.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    nextPhrase()
    onEnd?(text)
  }

  private func problem(_ message: String) {
    cancel()
    onProblem?(message)
  }

  func cancel() {
    generation += 1
    quietTimer?.invalidate()
    quietTimer = nil
    if engine.isRunning { engine.stop() }
    if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
    feed.switchTo(nil)
    task?.cancel()
    task = nil
    recognizer = nil
    latest = ""
  }
}
