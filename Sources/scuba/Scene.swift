import AppKit

/// A read-only copy of the active window. It never changes the action executor's
/// reference numbers or coordinate transform until a command asks for a screen.
struct WindowIndex {
  let window: AXUIElement
  let frame: CGRect
  let contents: CollectResult
  let revision: UInt64
  let started: TimeInterval

  static func usable(sameWindow: Bool, sameBounds: Bool, changed: Bool, age: TimeInterval) -> Bool {
    sameWindow && sameBounds && !changed && age >= 0 && age < 0.35
  }
}

extension LiveScreen {
  func indexFrontWindow(observation: Int, lastApp: inout pid_t?) {
    guard observing(observation), let app = frontmost(), app.processIdentifier != getpid() else { return }
    let fresh = lastApp != app.processIdentifier && wakeAccessibility(app)
    lastApp = app.processIdentifier
    guard let window = mainWindow(of: app.processIdentifier), let bounds = axFrame(window),
          let target = display(containing: CGPoint(x: bounds.midX, y: bounds.midY), in: displays()),
          let revision = observe(target, observation: observation) else { return }
    let started = ProcessInfo.processInfo.systemUptime
    let contents = collect(window: window, limit: 120, budget: 0.35, collectText: true)
    guard !Task.isCancelled, !fresh || !contents.elements.isEmpty,
          frontmost()?.processIdentifier == app.processIdentifier else { return }
    publish(WindowIndex(window: window, frame: bounds, contents: contents, revision: revision, started: started),
            observation: observation)
  }
}
