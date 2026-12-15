import AVFoundation
import Speech
import Accelerate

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
  private var lastSound: TimeInterval?
  private var floor: Float = 0.001

  var activity: TimeInterval? { lock.withLock { lastSound } }

  func switchTo(_ next: SFSpeechAudioBufferRecognitionRequest?) {
    lock.withLock {
      request?.endAudio()
      request = next
      lastSound = nil
    }
  }

  func append(_ audio: AVAudioPCMBuffer) {
    var level: Float = 0
    if let channel = audio.floatChannelData?.pointee, audio.frameLength > 0 {
      vDSP_rmsqv(channel, vDSP_Stride(audio.stride), &level, vDSP_Length(audio.frameLength))
    }
    lock.withLock {
      // Adapt to steady room noise without counting a pause in recognition as silence.
      let seconds = Float(audio.frameLength) / Float(max(1, audio.format.sampleRate))
      floor += (level - floor) * min(1, seconds / (level < floor ? 0.12 : 3))
      if level > max(0.003, floor * 1.8) { lastSound = ProcessInfo.processInfo.systemUptime }
      request?.append(audio)
    }
  }
}

/// Count silence already observed while the recognizer was producing a partial.
/// Never credit more than 300ms. New activity cancels the early finish.
enum SpeechEndpoint {
  static func delay(sinceTranscript: Double, sinceSound: Double?) -> Double {
    let fallback = max(0, 0.65 - sinceTranscript)
    guard let sinceSound, sinceSound >= 0 else { return fallback }
    return max(0, 0.35 - sinceTranscript, 0.65 - sinceSound)
  }
}

@MainActor
final class Listener: VoiceInput {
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
            self.scheduleEndpoint(at: ProcessInfo.processInfo.systemUptime)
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

  private func scheduleEndpoint(at transcript: TimeInterval) {
    quietTimer?.invalidate()
    let now = ProcessInfo.processInfo.systemUptime
    let delay = SpeechEndpoint.delay(sinceTranscript: now - transcript, sinceSound: feed.activity.map { now - $0 })
    guard delay > 0 else { finishPhrase(); return }
    quietTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self, self.quietTimer === timer else { return }
        self.scheduleEndpoint(at: transcript)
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
