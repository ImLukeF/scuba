import Foundation
import Combine

@MainActor
final class Model: ObservableObject {
  enum Phase { case idle, listening, typing, picking, working, done }

  @Published private(set) var phase: Phase = .idle
  @Published var typedText = "" {
    didSet { if phase == .typing, typedText != oldValue { draftSoon(typedText, after: 0.5) } }
  }
  private var hasSpeech = false
  @Published private(set) var answer: String?
  @Published private(set) var region: Region?
  @Published private(set) var status = ""
  @Published private(set) var listening = false
  @Published private(set) var pending: [String] = []
  @Published var continuous: Bool {
    didSet { if !continuous && listening && phase == .working { stopVoice() } }
  }
  var show: (() -> Void)?
  var hide: (() -> Void)?
  var renderCards: (([ScreenCard]) -> Void)?
  private var placedCards = NoteBoard.shared.cards {
    didSet { if oldValue != placedCards { renderCards?(placedCards) } }
  }
  private let listener: VoiceInput
  private let makeSession: (EngineName) -> TaskSession
  private let idleSeconds: TimeInterval
  /// After this long with no requests, the next one starts a fresh conversation with a warm engine.
  private let freshSeconds: TimeInterval
  /// Kept warm between requests, whether they come from the pill or the command line, so none pays start-up time.
  private var session: TaskSession?
  private var sessionEngine: EngineName?
  private var freshTimer: Timer?
  private var engineName = Config.load().engineName
  private var work: Task<Outcome, Never>?
  /// The running job looks done to you, and Scuba is making sure. You can ask for the next thing meanwhile.
  private var checking = false
  private var timer: Timer?
  private var draftTimer: Timer?
  private var turn = 0

  init(listener: VoiceInput? = nil, idleSeconds: TimeInterval = 30, freshSeconds: TimeInterval = 600,
       makeSession: @escaping (EngineName) -> TaskSession = { MacSession($0) }) {
    self.listener = listener ?? Listener()
    self.makeSession = makeSession
    self.idleSeconds = idleSeconds
    self.freshSeconds = freshSeconds
    continuous = UserDefaults.standard.object(forKey: "continuousVoice") as? Bool ?? true
    self.listener.onWords = { [weak self] words in
      guard let self, self.listening else { return }
      self.hasSpeech = !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      if self.phase == .listening {
        self.scheduleClose(after: self.idleSeconds)
        self.draftSoon(words, after: 0.25)
      }
    }
    self.listener.onEnd = { [weak self] words in self?.heard(words) }
    self.listener.onProblem = { [weak self] problem in
      guard let self, self.listening else { return }
      self.stopVoice()
      if self.phase != .working {
        self.phase = .done
        self.status = "Microphone unavailable"
        self.scheduleClose(after: 30)
      }
      self.answer = problem
    }
  }

  func hotkey() {
    guard phase != .picking else { return }
    if listening {
      if !hasSpeech { escape() }
      else { listener.finishPhrase() }
    } else if phase != .working {
      open(listening: true)
    }
  }

  func open(listening voice: Bool, region selection: Region? = nil) {
    guard phase != .working, phase != .picking else { return }
    if checking { standDown() }
    timer?.invalidate()
    if phase != .listening && phase != .typing { region = selection }
    stopVoice()
    changeEngine()
    if session == nil { begin(engineName) }
    answer = nil
    status = voice ? "Listening" : ""
    phase = voice ? .listening : .typing
    listening = voice
    show?()
    if voice {
      scheduleClose(after: idleSeconds)
      listener.start()
    }
  }

  /// Starts the engine at launch so the first request doesn't wait for it.
  func warmUp() {
    if session == nil { begin(engineName) }
  }

  /// Forgets earlier requests and starts a new conversation. False while a request is running.
  func startFresh(_ name: EngineName? = nil) -> Bool {
    guard work == nil else { return false }
    endSession()
    begin(name ?? engineName)
    return true
  }

  private func begin(_ name: EngineName) {
    sessionEngine = name
    session = makeSession(name)
  }

  func changeEngine() {
    let selected = Config.load().engineName
    guard selected != engineName else { return }
    if busy { escape() } else { endSession() }
    engineName = selected
    if phase == .listening || phase == .typing { begin(selected) }
  }

  func submit(_ text: String) {
    let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !task.isEmpty, phase == .typing else { return }
    ask(task)
  }

  private func heard(_ raw: String) {
    guard listening, phase == .listening || phase == .working else { return }
    let task = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    hasSpeech = false
    guard !task.isEmpty else { return }
    if !continuous { stopVoice() }
    ask(task)
  }

  /// Starts a request, or queues it behind the one that's running or being checked.
  private func ask(_ task: String) {
    guard busy else { _ = start(task, name: engineName, app: nil, selection: region); return }
    pending.append(task)
    guard phase != .working else { return }
    timer?.invalidate()
    typedText = ""
    status = "Looking"
    phase = .working
    show?()
  }

  /// With `rules`, it's another app's job: it keeps to them, and has a conversation of its own, so neither side sees
  /// what the other asked for.
  func start(_ task: String, name: EngineName, app: String?, selection: Region?, rules: Rules? = nil,
             report: ((String) -> Void)? = nil) -> Task<Outcome, Never>? {
    guard work == nil, phase != .picking else { return nil }
    if report != nil { guard phase == .idle || phase == .done else { return nil } }
    if rules == nil {
      if session != nil, sessionEngine != name { endSession() }
      if session == nil { begin(name) }
    }
    freshTimer?.invalidate()
    guard let active = rules == nil ? session : makeSession(name) else { return nil }
    timer?.invalidate()
    draftTimer?.invalidate()
    if !listening { region = nil; typedText = "" }
    answer = nil
    status = "Looking"
    phase = .working
    turn += 1
    let id = turn
    show?()
    setRules(rules)
    let job = Task { [weak self] in
      let outcome = await active.execute(task, app: app, region: selection, present: { [weak self] cards in
        guard let self, self.turn == id, !Task.isCancelled else { return }
        self.placedCards = cards
      }) { stage in
        report?(stage.text)
        Task { @MainActor [weak self] in
          guard let self, self.turn == id, let work = self.work, !work.isCancelled else { return }
          self.follow(stage)
        }
      }
      if rules != nil {
        setRules(nil)
        active.close()
        self?.session?.resume()
      }
      self?.finish(outcome, showResult: report == nil)
      return outcome
    }
    work = job
    return job
  }

  private func follow(_ stage: Stage) {
    switch stage {
    case .done where phase == .working && pending.isEmpty:
      checking = true
      status = "Done"
      phase = listening ? .listening : .done
      if !listening { region = nil }
      scheduleClose(after: listening ? idleSeconds : 2)
    case .fixing where checking:
      guard !isTakeoverTripped() else { return }
      checking = false
      timer?.invalidate()
      status = stage.text
      phase = .working
      show?()
    default:
      if phase == .working, !checking { status = stage.text }
    }
  }

  private func finish(_ outcome: Outcome, showResult: Bool) {
    let stopped = work?.isCancelled == true
    let checked = checking
    work = nil
    checking = false
    if stopped { stopVoice() }
    if stopped || !outcome.ok { pending.removeAll() }
    let readable = !outcome.ok || outcome.isAnswer
    answer = showResult && !stopped && readable && !outcome.result.isEmpty ? outcome.result : nil
    freshSoon()
    if !pending.isEmpty {
      let next = pending.removeFirst()
      _ = start(next, name: engineName, app: nil, selection: region)
      return
    }
    // You've been told it's done, and may be on to the next request.
    if checked, phase == .typing || phase == .picking || (!listening && outcome.ok && answer == nil) { return }
    if listening {
      phase = .listening
      status = "Listening"
      scheduleClose(after: idleSeconds)
    } else {
      region = nil
      status = stopped ? "Stopped" : (outcome.ok ? "Done" : "Couldn’t finish")
      phase = .done
      scheduleClose(after: answer == nil ? 2 : 30)
    }
  }

  /// Once you pause, has the engine start on what you've said so far. Nothing runs until you finish.
  private func draftSoon(_ words: String, after seconds: TimeInterval) {
    draftTimer?.invalidate()
    let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    draftTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] fired in
      MainActor.assumeIsolated {
        guard let self, self.draftTimer === fired, self.work == nil,
              self.phase == .listening || self.phase == .typing else { return }
        self.session?.prepare(text, region: self.region)
      }
    }
  }

  private func scheduleClose(after seconds: TimeInterval) {
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] fired in
      MainActor.assumeIsolated {
        guard let self, self.timer === fired, !self.busy || self.checking else { return }
        self.close()
      }
    }
  }

  private func stopVoice() {
    listening = false
    listener.cancel()
    hasSpeech = false
    typedText = ""
    pending.removeAll()
  }

  private func endSession() {
    session?.close()
    session = nil
  }

  /// Hides the pill. The engine stays warm, and the conversation starts fresh once nothing's been asked for a while.
  private func close() {
    timer?.invalidate()
    stopVoice()
    freshSoon()
    answer = nil
    status = ""
    region = nil
    phase = .idle
    show?()
  }

  private func freshSoon() {
    freshTimer?.invalidate()
    freshTimer = Timer.scheduledTimer(withTimeInterval: freshSeconds, repeats: false) { [weak self] fired in
      MainActor.assumeIsolated {
        guard let self, self.freshTimer === fired, self.phase == .idle || self.phase == .done else { return }
        _ = self.startFresh()
      }
    }
  }

  func escape() {
    if let work, !checking {
      guard !work.isCancelled else { return }
      stopVoice()
      status = "Stopping"
      work.cancel()
      tripTakeover(reason: "escape")
    } else {
      carryOn()
      close()
    }
  }

  /// You used your Mac while a job was running. Once it's done, that's only carrying on.
  func takenOver() { if checking { carryOn() } else { escape() } }

  /// Whoever asked for this job has gone, so it stops.
  func stop(_ job: Task<Outcome, Never>) { if work == job { escape() } }

  var hasCards: Bool { !placedCards.isEmpty }

  var busy: Bool { work != nil }

  /// You clicked, typed or asked for something after a job, so what it pointed out has done its work, and Scuba keeps
  /// its hands off if it's still making sure the job worked.
  func carryOn() {
    guard !busy || checking else { return }
    if checking { standDown() }
    guard NoteBoard.shared.clearHints() else { return }
    placedCards = NoteBoard.shared.cards
  }

  func clearScreen() { placedCards = NoteBoard.shared.clear() }

  func shutdown() {
    work?.cancel()
    timer?.invalidate()
    freshTimer?.invalidate()
    stopVoice()
    endSession()
  }

  func pickRegion() {
    guard phase != .working, phase != .picking else { return }
    if checking { standDown() }
    close()
    phase = .picking
    hide?()
    RegionPicker.shared.pick { [weak self] region in
      guard let self else { return }
      self.close()
      if let region { self.open(listening: true, region: region) }
    }
  }
}
