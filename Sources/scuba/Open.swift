// Opening things the way macOS does: an app by name or bundle id, a file or folder, or a web address. It's `open`,
// so an app that's already running comes forward and reopens a window if it has none, just like clicking it in the Dock.
import AppKit

/// Where an app is, by its name or bundle id.
func appURL(_ name: String) -> URL? {
  if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return app }
  let file = name.hasSuffix(".app") ? name : name + ".app"
  return installedAppURLs().first { $0.lastPathComponent.lowercased() == file.lowercased() } ?? runningApp(name)?.bundleURL
}

/// What `open` takes a target to be.
enum Opening {
  case app(String), file(String), address(String)

  init(_ target: String) {
    let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
    let path = target.hasPrefix("~") ? (target as NSString).expandingTildeInPath : target
    if path.hasPrefix("/") { self = .file(path); return }
    // Addresses start with a scheme: https://…, mailto:…, or a Settings page's x-apple.systempreferences:…
    if !target.contains(" "), URL(string: target)?.scheme != nil { self = .address(target); return }
    // "youtube.com/results" is an address too, unless it's an app's bundle id.
    if !target.contains(" "), !target.hasSuffix(".app"), target.contains("."),
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) == nil {
      self = .address("https://" + target)
      return
    }
    self = .app(target)
  }
}

/// The app an `open` action would open, or would open its file or address in.
func appToOpen(_ action: [String: Any]) -> URL? {
  if let app = action["app"] as? String, !app.isEmpty { return appURL(app) }
  switch Opening(action["target"] as? String ?? "") {
  case .app(let name): return appURL(name)
  case .file(let path):
    let file = URL(fileURLWithPath: path)
    return path.hasSuffix(".app") ? file : NSWorkspace.shared.urlForApplication(toOpen: file)
  case .address(let address): return URL(string: address).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
  }
}

/// Opens `target` (optionally in `app`) and returns what macOS said, or throws its error.
func openThing(_ target: String, with app: String? = nil) throws -> String {
  let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !target.isEmpty else { throw fail("Say what to open.") }
  var arguments: [String] = []
  if let app, !app.isEmpty { arguments += app.contains(".") && !app.contains(" ") ? ["-b", app] : ["-a", app] }
  switch Opening(target) {
  case .file(let place), .address(let place): arguments.append(place)
  case .app(let name):
    guard arguments.isEmpty else { throw fail("Give a path or web address to open in \(app ?? "").") }
    arguments += name.contains(".") && !name.contains(" ") && !name.hasSuffix(".app") ? ["-b", name] : ["-a", name]
  }
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
  process.arguments = arguments
  let errors = Pipe()
  process.standardError = errors
  process.standardOutput = FileHandle.nullDevice
  try process.run()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else {
    let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    throw fail(message.isEmpty ? "macOS couldn't open \(target)." : message)
  }
  return "opened \(target)"
}
