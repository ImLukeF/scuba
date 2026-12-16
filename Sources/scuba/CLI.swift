// The `scuba` command. Settings are changed here directly; everything that touches the screen goes to the app.
import AppKit

enum CLI {
  static func run(_ args: [String]) -> Int32 {
    guard let command = args.first else {
      return launchApp() ? 0 : 1
    }
    let rest = Array(args.dropFirst())
    switch command {
    case "help", "-h", "--help":
      print(usage)
      return 0
    case "engine":
      var config = Config.load()
      if let name = rest.first {
        guard EngineName(rawValue: name) != nil else { return problem("Engines: gemini, claude, codex, agy.") }
        config.engine = name
        config.save()
      }
      print("\(config.engine) (\(config.model(for: config.engineName).isEmpty ? "its default model" : config.model(for: config.engineName)))")
      return 0
    case "model":
      guard rest.count == 2, EngineName(rawValue: rest[0]) != nil else { return problem("scuba model <engine> <model>") }
      var config = Config.load()
      config.models[rest[0]] = rest[1]
      config.save()
      return 0
    case "key":
      guard rest.first == "gemini" else { return problem("scuba key gemini  (reads the key from stdin)") }
      guard let key = readLine(strippingNewline: true)?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
        return problem("Paste the key on stdin.")
      }
      return Config.setGeminiKey(key) ? 0 : problem("Couldn't save it in the Keychain.")
    case "screen":
      var request: [String: Any] = ["cmd": "screen"]
      if let app = option("--app", rest) { request["app"] = app }
      if let image = option("--image", rest) { request["image"] = URL(fileURLWithPath: image).path }
      if let raw = option("--region", rest) {
        guard let region = parseRegion(raw) else { return problem("--region x,y,w,h in screen points") }
        request["region"] = region
      }
      return send(request) { reply in
        if let text = reply["text"] as? String { print(text) }
        if let image = reply["image"] as? String { print("\nScreenshot: \(image)") }
        if let problem = reply["imageError"] as? String { print("\nNo screenshot: \(problem)") }
      }
    case "act":
      guard let raw = rest.first, let json = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) else {
        return problem("scuba act '<action JSON or list>'")
      }
      let actions = (json as? [[String: Any]]) ?? [(json as? [String: Any]) ?? [:]]
      return send(["cmd": "act", "actions": actions]) { reply in
        if let error = reply["error"] as? String { print("Failed at action \((reply["failedAt"] as? Int ?? 0) + 1): \(error)") }
        else { print("Done.") }
      }
    case "fresh":
      var request: [String: Any] = ["cmd": "fresh"]
      if let name = option("--engine", rest) { request["engine"] = name }
      return send(request) { _ in }
    case "do", "ask":
      let words = rest.prefix { !$0.hasPrefix("--") }.joined(separator: " ")
      guard !words.isEmpty else { return problem("scuba do \"<request>\"") }
      var request: [String: Any] = ["cmd": "do", "task": words]
      if let name = option("--engine", rest) {
        guard EngineName(rawValue: name) != nil else { return problem("Engines: gemini, claude, codex, agy.") }
        request["engine"] = name
      }
      if let app = option("--app", rest) { request["app"] = app }
      if let raw = option("--region", rest) {
        guard let region = parseRegion(raw) else { return problem("--region x,y,w,h in screen points") }
        request["region"] = region
      }
      let timings = rest.contains("--timings")
      return send(request) { reply in
        if let status = reply["status"] as? String { print("· \(status)") }
        else if let result = reply["result"] as? String {
          print(result)
          if timings { for line in reply["timings"] as? [String] ?? [] { print("⏱ \(line)") } }
        }
      }
    default:
      print(usage)
      return 1
    }
  }

  private static func option(_ name: String, _ args: [String]) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
  }

  private static func parseRegion(_ raw: String) -> [Double]? {
    let numbers = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    return numbers.count == 4 ? numbers : nil
  }

  private static func problem(_ message: String) -> Int32 {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    return 1
  }

  /// Opens Scuba.app in the background: the copy this binary lives in, or the installed one.
  @discardableResult
  static func launchApp() -> Bool {
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let bundle = me.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = bundle.pathExtension == "app" ? ["-g", bundle.path] : ["-g", "-b", "app.heyparley.scuba"]
    do { try open.run() } catch { return false }
    open.waitUntilExit()
    return open.terminationStatus == 0
  }

  private static func connect() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { bytes in
      let path = Array(socketPath.utf8.prefix(bytes.count - 1))
      bytes.copyBytes(from: path + [0])
    }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if connected == 0 { return fd }
    close(fd)
    return nil
  }

  /// Sends one request to the app (opening it if needed) and hands each line of the answer to `line`.
  private static func send(_ request: [String: Any], _ line: ([String: Any]) -> Void) -> Int32 {
    var fd = connect()
    if fd == nil {
      guard launchApp() else { return problem("Couldn't open Scuba.app.") }
      for _ in 0..<50 where fd == nil {
        usleep(100_000)
        fd = connect()
      }
    }
    guard let fd else { return problem("Scuba.app isn't answering.") }
    defer { close(fd) }
    guard var data = try? JSONSerialization.data(withJSONObject: request) else { return 1 }
    data.append(0x0A)
    _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 65_536)
    var ok = true
    while true {
      let count = read(fd, &chunk, chunk.count)
      if count <= 0 { break }
      buffer.append(contentsOf: chunk[0..<count])
      while let newline = buffer.firstIndex(of: 0x0A) {
        let lineData = buffer[buffer.startIndex..<newline]
        buffer.removeSubrange(buffer.startIndex...newline)
        guard let reply = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { continue }
        if reply["ok"] as? Bool == false {
          ok = false
          if reply["result"] == nil, reply["failedAt"] == nil, let error = reply["error"] as? String { _ = problem(error); continue }
        }
        line(reply)
      }
    }
    return ok ? 0 : 1
  }
}
