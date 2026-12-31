import Foundation
import Testing
@testable import scuba

@MainActor private final class SpeechStub: VoiceInput {
  var onWords: ((String) -> Void)?
  var onEnd: ((String) -> Void)?
  var onProblem: ((String) -> Void)?
  var active = false
  var draft = ""
  func start() { active = true }
  func finishPhrase() { onEnd?(draft); draft = "" }
  func cancel() { active = false }
  func say(_ text: String) {
    draft = text
    onWords?(text)
    finishPhrase()
  }
}

private final class SessionStub: TaskSession, @unchecked Sendable {
  private let lock = NSLock()
  private var requests: [String] = []
  private var drafts: [String] = []
  var prepared: [String] { lock.withLock { drafts } }
  func prepare(_ request: String, region: Region?) { lock.withLock { drafts.append(request) } }
  private var selections: [Region?] = []
  var regions: [Region?] { lock.withLock { selections } }
  private var inFlight = 0
  private var high = 0
  private var closed = false
  private let succeeds: Bool
  private let isAnswer: Bool
  init(succeeds: Bool = true, isAnswer: Bool = true) {
    self.succeeds = succeeds
    self.isAnswer = isAnswer
  }

  var seen: [String] { lock.withLock { requests } }
  var peak: Int { lock.withLock { high } }
  var stopped: Bool { lock.withLock { closed } }
  func close() { lock.withLock { closed = true } }

  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (Stage) -> Void) async -> Outcome {
    lock.withLock { requests.append(request); selections.append(region); inFlight += 1; high = max(high, inFlight) }
    defer { lock.withLock { inFlight -= 1 } }
    status(.doing("Processing"))
    try? await Task.sleep(for: .milliseconds(25))
    return Outcome(ok: succeeds, result: "Result " + request, steps: 1, seconds: 0.025, isAnswer: isAnswer)
  }
}

/// A job that says it's done, then checks until told how that went.
private final class CheckedStub: TaskSession, @unchecked Sendable {
  private let lock = NSLock()
  private var requests: [String] = []
  private var verdict: Outcome?
  private var report: ((Stage) -> Void)?
  var seen: [String] { lock.withLock { requests } }
  func close() {}
  func say(_ stage: Stage) { lock.withLock { report }?(stage) }
  func end(ok: Bool = true) {
    lock.withLock { verdict = Outcome(ok: ok, result: ok ? "Done." : "That may not have worked.", steps: 2, seconds: 1, isAnswer: false) }
  }

  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (Stage) -> Void) async -> Outcome {
    _ = startTakeover()
    lock.withLock { requests.append(request); verdict = nil; report = status }
    status(.done)
    while true {
      if let verdict = lock.withLock({ verdict }) { return verdict }
      try? await Task.sleep(for: .milliseconds(2))
    }
  }
}

@Suite(.serialized) @MainActor
struct SessionTests {
  @Test func knowsTheAppsOnThisMac() {
    let apps = installedApps()
    // One of each: an ordinary app, and one a folder further in.
    #expect(apps.contains("Calculator"))
    #expect(apps.contains("Terminal"))
    #expect(Set(apps).count == apps.count)
  }

  private func settle(_ model: Model) async throws {
    for _ in 0..<200 {
      if model.phase != .working { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Task never finished")
  }

  @Test func aRequestForAnotherEngineGetsThatEngine() async throws {
    var made: [EngineName] = []
    let model = Model(listener: SpeechStub()) { made.append($0); return SessionStub() }
    #expect(model.startFresh(.claude))
    _ = await model.start("One", name: .claude, app: nil, selection: nil)?.value
    try await settle(model)
    _ = await model.start("Two", name: .codex, app: nil, selection: nil)?.value
    #expect(made == [.claude, .codex])
  }

  @Test func anotherAppsJobKeepsItsRulesAndItsOwnConversation() async throws {
    var made: [SessionStub] = []
    let model = Model(listener: SpeechStub()) { _ in made.append(SessionStub()); return made.last! }
    _ = await model.start("Mine", name: .claude, app: nil, selection: nil)?.value
    try await settle(model)
    let rules = try Rules(["blockedApps": [String](), "blockedPatterns": [String](), "allowedApps": ["Notes"]])
    let job = model.start("Theirs", name: .claude, app: nil, selection: nil, rules: rules, report: { @Sendable _ in })
    #expect(currentRules()?.allowed == ["Notes"])
    _ = await job?.value
    #expect(currentRules() == nil)
    _ = await model.start("Mine again", name: .claude, app: nil, selection: nil)?.value
    #expect(made.map(\.seen) == [["Mine", "Mine again"], ["Theirs"]])
    #expect(made.map(\.stopped) == [false, true])
  }

  @Test func noExecutionForDraftOrCancelledSpeech() async throws {
    let speech = SpeechStub()
    let session = SessionStub()
    let model = Model(listener: speech) { _ in session }
    model.hotkey()
    speech.onWords?("Open Notes")
    speech.onWords?("Open Notes and")
    #expect(session.seen.isEmpty)
    model.escape()
    speech.onWords?("Late draft")
    #expect(session.seen.isEmpty)
  }

  @Test func voiceLeavesTypingFieldEmptyAndHidesActionReceipts() async throws {
    let speech = SpeechStub()
    let session = SessionStub(isAnswer: false)
    let model = Model(listener: speech) { _ in session }
    model.continuous = true
    model.hotkey()
    speech.onWords?("Open Finder")
    #expect(model.typedText.isEmpty)
    speech.onEnd?("Open Finder")
    try await settle(model)
    #expect(model.listening && model.answer == nil && session.seen == ["Open Finder"])
    speech.onProblem?("Speech unavailable")
    #expect(model.phase == .done && !speech.active && model.answer == "Speech unavailable")
    model.shutdown()
  }

  @Test func keepsListeningAndDrainsInOrder() async throws {
    let speech = SpeechStub()
    let session = SessionStub()
    var sessions = 0
    let model = Model(listener: speech) { _ in sessions += 1; return session }
    model.continuous = true
    #expect(!speech.active)
    model.hotkey()
    speech.say("first")
    speech.say("second")
    speech.say("third")
    #expect(model.pending == ["second", "third"])
    #expect(model.listening && speech.active)
    try await settle(model)
    #expect(model.phase == .listening)
    #expect(model.answer == "Result third")
    speech.say("fourth")
    try await settle(model)
    #expect(session.seen == ["first", "second", "third", "fourth"])
    #expect(sessions == 1 && session.peak == 1)
    model.escape()
    #expect(model.phase == .idle && !speech.active && !session.stopped)
  }

  @Test func selectionSurvivesQueuedAndLaterCommandsUntilStopped() async throws {
    let speech = SpeechStub()
    let session = SessionStub()
    let model = Model(listener: speech) { _ in session }
    model.continuous = true
    let area = Region(x: 20, y: 30, width: 230, height: 100)
    model.open(listening: true, region: area)
    speech.say("first")
    speech.say("second")
    try await settle(model)
    speech.say("third")
    try await settle(model)
    #expect(session.regions == [area, area, area])
    model.hotkey()
    #expect(model.region == nil && !speech.active)
  }

  @Test func stopDiscardsFollowUpsAndOldCallbacks() async throws {
    let speech = SpeechStub()
    let session = SessionStub()
    let model = Model(listener: speech) { _ in session }
    model.continuous = true
    model.hotkey()
    speech.say("first")
    speech.say("second")
    model.escape()
    speech.say("late callback")
    try await settle(model)
    #expect(!session.seen.contains("second") && !session.seen.contains("late callback"))
    #expect(model.pending.isEmpty && !session.stopped && !speech.active)
    #expect(model.status == "Stopped")
    model.shutdown()
  }

  @Test func failedTaskDoesNotTriggerDependentWork() async throws {
    let speech = SpeechStub()
    let session = SessionStub(succeeds: false)
    let model = Model(listener: speech) { _ in session }
    model.continuous = true
    model.open(listening: true)
    speech.say("first")
    speech.say("use the result")
    try await settle(model)
    #expect(session.seen == ["first"])
    #expect(model.listening && speech.active && model.pending.isEmpty)
    #expect(model.answer == "Result first")
    speech.say("try again")
    try await settle(model)
    #expect(session.seen == ["first", "try again"])
    model.shutdown()
  }

  @Test func silenceHidesThePillButKeepsTheEngineWarm() async throws {
    let speech = SpeechStub()
    let session = SessionStub()
    let model = Model(listener: speech, idleSeconds: 0.08) { _ in session }
    model.continuous = true
    model.hotkey()
    speech.say("hello")
    try await settle(model)
    #expect(model.listening)
    try await Task.sleep(for: .milliseconds(200))
    #expect(model.phase == .idle && !session.stopped && !speech.active)
    model.hotkey()
    speech.say("again")
    try await settle(model)
    #expect(session.seen == ["hello", "again"])
    model.shutdown()
  }

  @Test func aQuietSpellStartsAFreshConversation() async throws {
    let speech = SpeechStub()
    var made: [SessionStub] = []
    let model = Model(listener: speech, idleSeconds: 0.05, freshSeconds: 0.1) { _ in
      let next = SessionStub()
      made.append(next)
      return next
    }
    model.warmUp()
    model.open(listening: false)
    model.submit("first")
    try await settle(model)
    try await Task.sleep(for: .milliseconds(400))
    #expect(made.count == 2 && made[0].stopped && !made[1].stopped)
    model.open(listening: false)
    model.submit("second")
    try await settle(model)
    #expect(made[0].seen == ["first"] && made[1].seen == ["second"])
    model.shutdown()
  }

  @Test func oneShotAndTypingNeverReopenMicrophone() async throws {
    for voice in [true, false] {
      let speech = SpeechStub()
      let session = SessionStub()
      let model = Model(listener: speech) { _ in session }
      model.continuous = !voice
      model.open(listening: voice)
      if voice { speech.say("once") } else { model.submit("once") }
      try await settle(model)
      #expect(model.phase == .done && !speech.active && !session.stopped)
      #expect(session.seen == ["once"])
      model.shutdown()
    }
  }



  @Test func draftsWhatYouSayOnceYouPause() async throws {
    let speech = SpeechStub()
    let session = SessionStub()
    let model = Model(listener: speech, makeSession: { _ in session })
    model.open(listening: true)
    speech.onWords?("open my")
    speech.onWords?("open my downloads")
    try await Task.sleep(for: .milliseconds(400))
    #expect(session.prepared == ["open my downloads"])
    speech.draft = "open my downloads"
    speech.finishPhrase()
    try await settle(model)
    #expect(session.seen == ["open my downloads"])
  }

  @Test func draftsMatchTheSameWords() {
    #expect(sameWords("Open my downloads.", "open my Downloads"))
    #expect(!sameWords("open my", "open my downloads"))
  }

  private func until(_ what: String, _ ready: () -> Bool) async throws {
    for _ in 0..<400 {
      if ready() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Never happened: \(what)")
  }

  /// A typed request that says it's done and is still being checked.
  private func checking() async throws -> (Model, CheckedStub) {
    let session = CheckedStub()
    let model = Model(listener: SpeechStub()) { _ in session }
    model.continuous = false
    model.open(listening: false)
    model.submit("first")
    try await until("done") { model.status == "Done" && model.phase == .done }
    #expect(model.busy)
    return (model, session)
  }

  @Test func saysDoneWhileItMakesSure() async throws {
    let (model, session) = try await checking()
    session.end()
    try await until("checked") { !model.busy }
    #expect(model.status == "Done" && model.answer == nil)
    model.shutdown()
  }

  @Test func saysItIsFixingWhatDidNotWork() async throws {
    let (model, session) = try await checking()
    session.say(.fixing)
    try await until("fixing") { model.phase == .working && model.status == "Fixing" }
    session.say(.done)
    try await until("done again") { model.phase == .done && model.status == "Done" }
    session.end()
    try await until("checked") { !model.busy }
    model.shutdown()
  }

  @Test func keepsItsHandsOffOnceYouCarryOn() async throws {
    let (model, session) = try await checking()
    model.carryOn()
    #expect(isTakeoverTripped())
    session.say(.fixing)
    try await Task.sleep(for: .milliseconds(30))
    #expect(model.phase == .done && model.status == "Done")
    session.end(ok: false)
    try await until("checked") { !model.busy }
    #expect(model.answer == "That may not have worked.")
    model.shutdown()
  }

  @Test func takesTheNextRequestWhileItMakesSure() async throws {
    let (model, session) = try await checking()
    model.open(listening: false)
    #expect(model.phase == .typing && isTakeoverTripped())
    model.takenOver()
    #expect(model.phase == .typing)
    model.submit("second")
    #expect(model.pending == ["second"] && session.seen == ["first"])
    session.end()
    try await until("second") { session.seen == ["first", "second"] }
    session.end()
    try await until("checked") { !model.busy }
    model.shutdown()
  }

  @Test func aCheckThatEndsLeavesWhatYouAreTypingAlone() async throws {
    let (model, session) = try await checking()
    model.open(listening: false)
    model.typedText = "half a requ"
    session.end()
    try await until("checked") { !model.busy }
    #expect(model.phase == .typing && model.typedText == "half a requ")
    model.shutdown()
  }
}
