// Opening things the way macOS does: an app by name or bundle id, a file or folder, or a web address. It's `open`,
// so an app that's already running comes forward and reopens a window if it has none, just like clicking it in the Dock.
import AppKit

/// Where an app is, by its name or bundle id.
func appURL(_ name: String) -> URL? {
  if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return app }
  let file = name.hasSuffix(".app") ? name : name + ".app"
  return installedAppURLs().first { $0.lastPathComponent.lowercased() == file.lowercased() } ?? runningApp(name)?.bundleURL
}

/// Opens `target` (optionally in `app`) and returns what macOS said, or throws its error.
func openThing(_ target: String, with app: String? = nil) throws -> String {
  let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !target.isEmpty else { throw fail("Say what to open.") }
  var expanded = target.hasPrefix("~") ? (target as NSString).expandingTildeInPath : target
  let isPath = expanded.hasPrefix("/")
  // Addresses start with a scheme: https://…, mailto:…, or a Settings page's x-apple.systempreferences:…
  var isAddress = !target.contains(" ") && URL(string: target)?.scheme != nil
  // "youtube.com/results" is an address too, unless it's an app's bundle id.
  if !isPath, !isAddress, !target.contains(" "), !target.hasSuffix(".app"), target.contains("."),
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) == nil {
    expanded = "https://" + target
    isAddress = true
  }
  var arguments: [String] = []
  if let app, !app.isEmpty { arguments += app.contains(".") && !app.contains(" ") ? ["-b", app] : ["-a", app] }
  if isPath || isAddress { arguments.append(expanded) }
  else if arguments.isEmpty { arguments += target.contains(".") && !target.contains(" ") && !target.hasSuffix(".app") ? ["-b", target] : ["-a", target] }
  else { throw fail("Give a path or web address to open in \(app ?? "").") }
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
