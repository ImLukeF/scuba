import Foundation

/// One interaction, with one owner of the Mac and one provider conversation.
protocol TaskSession: AnyObject {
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
    let context = recent.isEmpty ? "" :
      "Previous completed turns for reference only. Do not repeat actions.\n" + recent.joined(separator: "\n") + "\n\n"
    let outcome = await runTask(request, context: context, session: self, app: app, region: region,
                                exclude: overlayWindowIDs, present: present, status: status)
    if outcome.ok {
      let row = ["request": String(request.prefix(400)), "result": String(outcome.result.prefix(600))]
      if let data = try? JSONEncoder().encode(row) {
        recent.append(String(decoding: data, as: UTF8.self))
        recent = Array(recent.suffix(4))
      }
    }
    return outcome
  }

  func pauseCapture() { screen.pause() }

  func close() {
    screen.close()
    _ = stopTakeover()
    hudClear()
    brain.close(session: id)
  }
}
