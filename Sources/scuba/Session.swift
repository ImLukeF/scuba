import Foundation

/// One stretch of talking to Scuba: one engine conversation, so follow-ups can refer back ("now close it").
protocol TaskSession: AnyObject {
  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (String) -> Void) async -> Outcome
  func close()
}

final class MacSession: TaskSession {
  let brain: Engine
  let id = UUID().uuidString
  /// The engine has the conversation so far, so later steps only send what changed.
  var primed = false
  private var recent: [String] = []

  init(_ name: EngineName) {
    let brain = engine(name)
    self.brain = brain
    _ = startTakeover()
    Task.detached { brain.warm(system: loopSystem) }
  }

  func execute(_ request: String, app: String?, region: Region?,
               present: @MainActor @Sendable ([ScreenCard]) -> Void,
               status: @escaping (String) -> Void) async -> Outcome {
    // Engines that don't keep the conversation get the last few requests and results instead.
    let context = recent.isEmpty ? "" : "Earlier in this session (done already):\n" + recent.joined(separator: "\n") + "\n\n"
    let outcome = await runTask(request, context: context, session: self, app: app, region: region,
                                exclude: overlayWindowIDs, present: present, status: status)
    if outcome.ok {
      recent.append("- \(request.prefix(300)) → \(outcome.result.prefix(300))")
      recent = Array(recent.suffix(4))
    }
    return outcome
  }

  func close() {
    _ = stopTakeover()
    hudClear()
    brain.close(session: id)
  }
}
