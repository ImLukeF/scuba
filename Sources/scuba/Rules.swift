// Limits another app puts on a job it hands Scuba: the apps Scuba may not see or work in. Like the lock on terminals,
// they're enforced here, not left to the engine. One job runs at a time, so there's one set of rules at a time.
import AppKit

struct Rules {
  enum Verdict { case fine, blocked, notAllowed }

  /// Matched whole against an app's names and bundle id.
  private let blocked: Set<String>
  /// Matched anywhere in them.
  private let patterns: [NSRegularExpression]
  /// When there are any, the only apps the job may use.
  let allowed: [String]

  /// Throws unless every part is there, so a job never runs with looser limits than its sender meant.
  init(_ raw: Any?) throws {
    guard let raw = raw as? [String: Any], let blocked = raw["blockedApps"] as? [String],
      let patterns = raw["blockedPatterns"] as? [String], let allowed = raw["allowedApps"] as? [String]
    else { throw fail("That job didn't say which apps it may use.") }
    self.blocked = Set(blocked.map(evened))
    self.patterns = try patterns.map { try NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    self.allowed = allowed
  }

  func verdict(_ names: [String]) -> Verdict {
    let names = names.map(evened).filter { !$0.isEmpty }
    let isBlocked = names.contains { name in
      blocked.contains(name) || patterns.contains { $0.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil }
    }
    if isBlocked { return .blocked }
    return allowed.isEmpty || !Set(allowed.map(evened)).isDisjoint(with: names) ? .fine : .notAllowed
  }
}

/// An app name without what doesn't show: case, width, invisible characters and a trailing ".app".
private func evened(_ name: String) -> String {
  let shown = name.precomposedStringWithCompatibilityMapping.unicodeScalars
    .filter { $0.properties.generalCategory != .format }
  let text = String(String.UnicodeScalarView(shown)).replacingOccurrences(of: "[’‘]", with: "'", options: .regularExpression)
    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  return text.hasSuffix(".app") ? String(text.dropLast(4)) : text
}

private var rules: Rules?

func currentRules() -> Rules? { stateLock.withLock { rules } }
func setRules(_ next: Rules?) { stateLock.withLock { rules = next } }

private func names(_ app: NSRunningApplication?) -> [String] {
  [app?.localizedName, app?.bundleIdentifier, app?.bundleURL?.lastPathComponent].compactMap { $0 }
}

private func names(_ app: URL) -> [String] {
  [app.lastPathComponent, FileManager.default.displayName(atPath: app.path), Bundle(url: app)?.bundleIdentifier].compactMap { $0 }
}

func offLimits(_ app: NSRunningApplication) -> Bool { currentRules().map { $0.verdict(names(app)) != .fine } ?? false }

/// Whether the job's rules keep Scuba out of a process. Scuba's own windows are handled apart.
func offLimits(_ pid: pid_t, name: String? = nil) -> Bool { verdict(pid, name: name).map { $0 != .fine } ?? false }

private func verdict(_ pid: pid_t, name: String? = nil) -> Rules.Verdict? {
  guard let rules = currentRules(), pid != getpid() else { return nil }
  return rules.verdict(names(NSRunningApplication(processIdentifier: pid)) + [name].compactMap { $0 })
}

private struct ShownWindow {
  let id: CGWindowID
  let pid: pid_t
  let owner: String?
  let layer: Int
  let bounds: CGRect
}

/// Every window on screen, front to back.
private func shownWindowList() -> [ShownWindow] {
  let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
  return info.compactMap { window in
    guard let id = window[kCGWindowNumber as String] as? Int, let pid = window[kCGWindowOwnerPID as String] as? Int else { return nil }
    let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
    return ShownWindow(id: CGWindowID(id), pid: pid_t(pid), owner: window[kCGWindowOwnerName as String] as? String,
                       layer: window[kCGWindowLayer as String] as? Int ?? 0, bounds: bounds)
  }
}

/// The windows the job's rules keep out of every picture.
func hiddenWindows() -> Set<CGWindowID> {
  guard currentRules() != nil else { return [] }
  return Set(shownWindowList().filter { offLimits($0.pid, name: $0.owner) }.map(\.id))
}

/// Whether a click here would land in an app the job may not use.
private func offLimits(at point: CGPoint) -> Bool {
  var hit: AXUIElement?
  AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
  if let hit, offLimits(owner(of: hit)) { return true }
  // Some apps answer nothing there, so the windows themselves are checked too.
  for window in shownWindowList() where window.bounds.contains(point) && window.pid != getpid() {
    let found = verdict(window.pid, name: window.owner)
    // System overlays can cover the whole screen without taking clicks, so only a blocked app's counts up there.
    if window.layer != 0 { if found == .blocked { return true } } else { return found != .fine }
  }
  return false
}

func owner(of element: AXUIElement) -> pid_t {
  var pid: pid_t = 0
  AXUIElementGetPid(element, &pid)
  return pid
}

/// The app that would get what's typed. A floating panel, like a password manager's search, has the keyboard without
/// its app being in front.
private func keyboardOffLimits() -> Bool {
  if let front = frontApp(), offLimits(front) { return true }
  guard let focused = ax(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute) else { return false }
  return offLimits(owner(of: focused as! AXUIElement))
}

let offLimitsMessage = "That app is off limits for this job. Do it another way, or answer that it needs an app you can't use."

/// Stops an action that would work in an app the job's rules rule out.
func guardRules(_ action: [String: Any]) throws {
  guard let rules = currentRules() else { return }
  let refused: Bool
  switch action["type"] as? String {
  case "open":
    let asked = [action["app"], action["target"]].compactMap { $0 as? String }
    refused = rules.verdict(appToOpen(action).map(names) ?? asked) != .fine
  case "click", "drag", "scroll", "move":
    let spots = action["points"] as? [[String: Any]] ?? (action["x"] == nil && action["ref"] == nil ? [] : [action])
    refused = try spots.isEmpty ? offLimits(at: currentMouse()) : spots.contains { offLimits(at: try place($0)) }
  case "click_ref", "click_text", "type", "paste", "fill", "pick", "key": refused = keyboardOffLimits()
  default: refused = false
  }
  if refused { throw fail(offLimitsMessage) }
}
