import Foundation

/// One interaction, with one owner of the Mac and one provider conversation.
protocol TaskSession: AnyObject {
  func prepareVoice()
  func preview(_ words: String)
  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (String) -> Void) async -> Outcome
  func pauseCapture()
  func close()
}

final class MacSession: TaskSession {
  let brain: Engine
  let id = UUID().uuidString
  let screen = LiveScreen()
  private let prediction = Prediction()
  private var recent: [String] = []

  init(_ name: EngineName) {
    let brain = engine(name)
    self.brain = brain
    _ = startTakeover()
    Task.detached { brain.warm(system: loopSystem) }
  }

  func prepareVoice() { Task.detached { Prediction.warm() } }

  func preview(_ words: String) {
    guard !words.isEmpty else { prediction.cancel(); return }
    prediction.update(words)
    screen.startObserving()
  }

  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (String) -> Void) async -> Outcome {
    let context = recent.isEmpty ? "" :
      "Previous completed turns for reference only. Do not repeat actions.\n" + recent.joined(separator: "\n") + "\n\n"
    let outcome: Outcome
    if app == nil, region == nil, let name = prediction.take(request),
       let match = OpenTarget.named(name), !Task.isCancelled, !isTakeoverTripped() {
      let start = Date()
      status("Opening \(name)")
      beginActionWindow()
      defer { endActionWindow() }
      do {
        _ = try match.open()
        screen.didAct()
        outcome = Outcome(ok: true, result: "Opened \(name)", steps: 1, seconds: -start.timeIntervalSinceNow, isAnswer: false)
      } catch {
        outcome = Outcome(ok: false, result: (error as? Failure)?.message ?? error.localizedDescription,
                          steps: 1, seconds: -start.timeIntervalSinceNow)
      }
    } else {
      outcome = await runTask(request, context: context, session: self, app: app, region: region,
                              exclude: overlayWindowIDs, present: present, status: status)
    }
    if outcome.ok {
      let row = ["request": String(request.prefix(400)), "result": String(outcome.result.prefix(600))]
      if let data = try? JSONEncoder().encode(row) {
        recent.append(String(decoding: data, as: UTF8.self))
        recent = Array(recent.suffix(4))
      }
    }
    return outcome
  }

  func pauseCapture() { prediction.cancel(); screen.pause() }

  func close() {
    prediction.cancel()
    screen.close()
    _ = stopTakeover()
    hudClear()
    brain.close(session: id)
  }
}
