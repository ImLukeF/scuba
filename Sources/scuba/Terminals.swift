// Terminal apps are off limits unless the user names the one they want. This is a lock, not advice to the engine: a
// command typed in the wrong place can lose files, and nothing on screen would say so.
import AppKit
import UniformTypeIdentifiers

private var shellApps: [URL: Bool] = [:]

/// Whether macOS counts an app as a shell: it says so itself, by opening command files and programs.
func isShell(_ app: URL) -> Bool {
  if let known = stateLock.withLock({ shellApps[app] }) { return known }
  let runnable: Set<String> = [UTType.unixExecutable.identifier, "com.apple.terminal.shell-script"]
  let opens = Bundle(url: app)?.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
  let found = opens.contains {
    $0["CFBundleTypeRole"] as? String == "Shell" || !runnable.isDisjoint(with: $0["LSItemContentTypes"] as? [String] ?? [])
  }
  stateLock.withLock { shellApps[app] = found }
  return found
}

private func app(owning element: AXUIElement) -> URL? { NSRunningApplication(processIdentifier: owner(of: element))?.bundleURL }

/// The app an action would work in, when it can do something there.
private func target(of action: [String: Any]) -> URL? {
  switch action["type"] as? String {
  case "open": return appToOpen(action)
  case "click", "drag":
    let spot = (action["points"] as? [[String: Any]])?.last ?? action
    guard let point = try? place(spot) else { return nil }
    var hit: AXUIElement?
    AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
    return hit.flatMap(app(owning:)) ?? frontmost()?.bundleURL
  case "click_ref", "click_text", "type", "paste", "fill", "pick", "key": return frontmost()?.bundleURL
  default: return nil
  }
}

/// Stops an action that would work in a terminal the user hasn't named in this conversation.
func guardTerminals(_ action: [String: Any], asked: [String]) throws {
  guard let app = target(of: action), isShell(app) else { return }
  let name = app.deletingPathExtension().lastPathComponent
  guard !asked.contains(where: { mentions($0, name) }) else { return }
  throw fail("\(name) is locked: it's only for when the user asks for \(name) by name. Do this another way, or answer that they'd need to ask for \(name).")
}
