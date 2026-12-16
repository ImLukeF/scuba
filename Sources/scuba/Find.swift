import AppKit

// Actions that find what they need on screen when they run, not on the screenshot the engine saw. With them, one
// reply can carry on past a page load, an app opening or a dialog, without stopping to look again.

/// The controls and visible text of the front app's focused window, read now.
private func frontWindowNow() -> CollectResult? {
  guard let app = frontmost() else { return nil }
  _ = wakeAccessibility(app)
  guard let window = mainWindow(of: app.processIdentifier) else { return nil }
  return collect(window: window, limit: 400, budget: 0.2, collectText: true)
}

/// The control whose label, value or placeholder is `text`: an exact match first, else the first that contains it.
private func control(saying text: String, in found: CollectResult) -> Ref? {
  let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  guard !wanted.isEmpty else { return nil }
  let said = found.elements.map { ref, item in
    (ref, ["label", "value", "placeholder"].compactMap { (item[$0] as? String)?.lowercased() })
  }
  return said.first { $0.1.contains(wanted) }?.0 ?? said.first { $0.1.contains { $0.contains(wanted) } }?.0
}

private func waitLimit(_ action: [String: Any], default seconds: Double) -> Double {
  min(max(Double((action["ms"] as? Int) ?? Int(seconds * 1000)) / 1000, 0.1), 10)
}

/// Clicks the control that says `text` once it's on screen.
func clickText(_ action: [String: Any], hud: Bool) throws -> String {
  let text = action["text"] as? String ?? ""
  var target: Ref?
  waitUntil(seconds: waitLimit(action, default: 3)) {
    target = frontWindowNow().flatMap { control(saying: text, in: $0) }
    return target != nil
  }
  guard let target else { throw fail("Nothing saying \"\(text)\" showed up in the front window.") }
  if hud {
    let bounds = displayBoundsFor(CGPoint(x: target.frame.midX, y: target.frame.midY))
    DispatchQueue.main.async { _ = hudHighlightOnMain(target: .rect(target.frame), on: bounds, label: nil, durationMs: 900) }
  }
  return clickRef(target, button: (action["button"] as? String) ?? "left", count: (action["count"] as? Int) ?? 1)
}

/// Waits until an app is in front, or some text shows in the front window.
func waitFor(_ action: [String: Any]) throws -> String {
  let limit = waitLimit(action, default: 5)
  if let name = action["app"] as? String {
    let ready = waitUntil(seconds: limit) {
      guard let app = runningApp(name) else { return false }
      return frontmost()?.processIdentifier == app.processIdentifier && mainWindow(of: app.processIdentifier) != nil
    }
    guard ready else { throw fail("\(name) didn't come to the front.") }
    return "ready"
  }
  let text = (action["text"] as? String ?? "").lowercased()
  guard !text.isEmpty else { throw fail("wait_for needs text or app.") }
  let ready = waitUntil(seconds: limit) {
    guard let now = frontWindowNow() else { return false }
    return control(saying: text, in: now) != nil || now.text.contains { $0.lowercased().contains(text) }
  }
  guard ready else { throw fail("\"\(text)\" didn't show up.") }
  return "ready"
}
