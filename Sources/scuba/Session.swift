import Foundation

/// One stretch of talking to Scuba: one engine conversation, so follow-ups can refer back ("now close it").
protocol TaskSession: AnyObject {
  /// Starts working out the first step of what you're saying, before you've finished. Nothing runs yet.
  func prepare(_ request: String, region: Region?)
  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (Stage) -> Void) async -> Outcome
  func close()
  /// Another session closed while this one stayed open.
  func resume()
}

extension TaskSession {
  func prepare(_ request: String, region: Region?) {}
  func resume() {}
}

final class MacSession: TaskSession, @unchecked Sendable {
  let brain: Engine
  let id = UUID().uuidString
  /// The engine has the conversation so far, so later steps only send what changed.
  var primed = false
  /// The engine's last reply was to a draft of a request you then said differently; none of it ran.
  private var cutOff = false
  private var recent: [String] = []
  /// What the user has asked for in this conversation, in their words.
  private(set) var asked: [String] = []
  private var told: [String] = []
  private let lock = NSLock()
  private var draft: Draft?
  private var wanted: (request: String, region: Region?)?
  /// A request is running, so the engine isn't free for drafts.
  private var busy = false

  init(_ name: EngineName) {
    let brain = engine(name)
    self.brain = brain
    _ = startTakeover()
    Task.detached { brain.warm(system: loopSystem) }
  }

  /// Engines that don't keep the conversation get the last few requests and results instead.
  var context: String {
    recent.isEmpty ? "" : "Earlier in this session (done already):\n" + recent.joined(separator: "\n") + "\n\n"
  }

  /// The apps on this Mac, unless the engine already has this same list.
  func apps() -> String {
    let rules = currentRules()
    if let allowed = rules?.allowed, !allowed.isEmpty { return primed ? "" : "You may only use these apps: \(allowed.joined(separator: ", "))\n\n" }
    let apps = installedApps().filter { rules?.verdict([$0]) != .blocked }
    guard !primed || apps != told else { return "" }
    told = apps
    return "Apps on this Mac: \(apps.joined(separator: ", "))\n\n"
  }

  /// Says once, at the start of the next prompt, that the engine was last asked for a draft that never ran.
  func takeCutOff() -> String {
    defer { cutOff = false }
    return cutOff ? "The request before this one was cut off mid-sentence, and none of it ran.\n\n" : ""
  }

  func prepare(_ request: String, region: Region?) {
    lock.lock()
    defer { lock.unlock() }
    guard !busy else { return }
    if let draft, draft.answers(request) { return }
    if let draft, !brain.stateful { draft.cancel() }
    else if let draft, !draft.finished {
      // It can only answer one thing at a time, so the old draft goes first.
      wanted = (request, region)
      draft.drop()
      return
    }
    else if let draft, draft.asked { cutOff = primed }
    wanted = nil
    draft = Draft(request, session: self, region: region) { [weak self] in self?.drafted() }
  }

  /// A draft finished. If you've said more since, draft that instead.
  private func drafted() {
    lock.lock()
    let next = wanted
    lock.unlock()
    if let next { prepare(next.request, region: next.region) }
  }

  /// The draft made from these words, if there is one. A draft of other words is let go: an engine that keeps the
  /// conversation is stopped first, or finishes it if it can't be, since it can only answer one thing at a time.
  private func claim(_ request: String) async -> Draft? {
    let current: Draft? = lock.withLock {
      defer { draft = nil; wanted = nil; busy = true }
      return draft
    }
    guard let current else { return nil }
    if current.answers(request) { return current }
    if brain.stateful {
      current.drop()
      await current.settle()
      if current.asked { cutOff = primed }
    } else {
      current.cancel()
    }
    return nil
  }

  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (Stage) -> Void) async -> Outcome {
    let head = await claim(request)
    asked.append(request)
    // A takeover stops the request it happened in, not the next one: the session outlives requests.
    _ = startTakeover()
    let outcome = await runTask(request, session: self, head: app == nil ? head : nil, app: app, region: region,
                                exclude: overlayWindowIDs, present: present, status: status)
    lock.withLock { busy = false }
    if outcome.ok {
      recent.append("- \(request.prefix(300)) → \(outcome.result.prefix(300))")
      recent = Array(recent.suffix(4))
    }
    return outcome
  }

  /// Closing the other one stopped Scuba watching for your clicks and keys.
  func resume() { _ = startTakeover() }

  func close() {
    lock.withLock { draft?.cancel(); draft = nil; wanted = nil }
    _ = stopTakeover()
    hudClear()
    brain.close(session: id)
  }
}

/// True when two transcripts say the same words, give or take punctuation and case.
func sameWords(_ one: String, _ other: String) -> Bool {
  func words(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
  return words(one) == words(other)
}

/// The first step of a request worked out while you're still saying it: the screen read and the engine asked, with
/// its reply kept until you finish. Nothing in it runs unless your finished words match.
final class Draft: @unchecked Sendable {
  let request: String
  private let lock = NSLock()
  private var text = ""
  private var sink: ((String) -> Void)?
  private var seen: [String: Any] = [:]
  private var done = false
  private var dropped = false
  private var sent = false
  private let brain: Engine
  private let conversation: String
  private var task: Task<String, Error>!

  init(_ request: String, session: MacSession, region: Region?, then: @escaping () -> Void) {
    self.request = request
    brain = session.brain
    conversation = session.id
    task = Task.detached { [self] in
      defer {
        lock.withLock { done = true }
        then()
      }
      do {
        let screen = try readScreenNow(app: nil, region: region, exclude: overlayWindowIDs())
        let image = try screenshot(screen)
        lock.withLock { seen = screen }
        let wanted = lock.withLock {
          sent = !dropped
          return sent
        }
        guard wanted else { throw Interrupted() }
        let prompt = stepPrompt(request, step: 1, screen: screen, region: region, session: session, trace: [])
        let reply = try await askPatiently(brain, prompt: prompt, images: [image], session: session.id) { [self] piece in
          lock.withLock {
            text += piece
            sink?(piece)
          }
        }
        session.primed = brain.stateful
        return reply
      } catch is Interrupted {
        throw Interrupted()
      } catch {
        session.primed = false
        throw error
      }
    }
  }

  var finished: Bool { lock.withLock { done } }
  /// The engine was asked, so the draft is part of its conversation.
  var asked: Bool { lock.withLock { sent } }
  var screen: [String: Any] { lock.withLock { seen } }

  func answers(_ words: String) -> Bool { sameWords(words, request) }

  /// The reply so far, then each piece as it arrives, then the whole reply.
  func follow(_ onText: @escaping (String) -> Void) async throws -> String {
    lock.withLock {
      sink = onText
      if !text.isEmpty { onText(text) }
    }
    return try await task.value
  }

  /// Lets go of a draft nobody wants. One that hasn't asked yet never does. One that has is stopped, if the engine can
  /// stop mid-reply and keep the conversation; otherwise its reply runs to the end.
  func drop() {
    lock.withLock { dropped = true }
    _ = brain.interrupt(session: conversation)
  }

  func settle() async { _ = try? await task.value }
  func cancel() { task.cancel() }
}
