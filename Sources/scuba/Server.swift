// The CLI talks to the running app over a local socket, so every command uses the app's Screen Recording and
// Accessibility permissions, and `screen` then `act` share the same refs (e12 means the same control in both).
// One JSON request per connection; the answer is JSON lines.
import Foundation

let socketPath = Config.folder.appendingPathComponent("scuba.sock").path

/// The job a request started, once it has.
private final class Started: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Task<Outcome, Never>?
  var job: Task<Outcome, Never>? {
    get { lock.withLock { current } }
    set { lock.withLock { current = newValue } }
  }
}

final class Server {
  private var listener: Int32 = -1

  func start(model: Model) {
    unlink(socketPath)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { bytes in
      let path = Array(socketPath.utf8.prefix(bytes.count - 1))
      bytes.copyBytes(from: path + [0])
    }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, listen(fd, 8) == 0 else { close(fd); return }
    chmod(socketPath, 0o600)
    listener = fd
    Thread.detachNewThread {
      while true {
        let client = accept(fd, nil, nil)
        if client < 0 { return }
        // Writing to someone who's gone is an error to ignore, not the end of Scuba.
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread.detachNewThread { Server.serve(client, model: model) }
      }
    }
  }

  func stop() {
    if listener >= 0 { close(listener) }
    unlink(socketPath)
  }

  private static func serve(_ client: Int32, model: Model) {
    defer { close(client) }
    var data = Data()
    var byte: UInt8 = 0
    while read(client, &byte, 1) == 1, byte != 0x0A { data.append(byte) }
    let reply: ([String: Any]) -> Void = { object in
      guard var line = try? JSONSerialization.data(withJSONObject: object) else { return }
      line.append(0x0A)
      line.withUnsafeBytes { _ = write(client, $0.baseAddress, line.count) }
    }
    guard let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return reply(["ok": false, "error": "Bad request."])
    }
    do {
      try handle(request, model, client: client, reply)
    } catch {
      reply(["ok": false, "error": (error as? Failure)?.message ?? error.localizedDescription])
    }
  }

  private static func region(_ raw: Any?) -> Region? {
    guard let numbers = raw as? [Double], numbers.count == 4 else { return nil }
    return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
  }

  private static func hungUp(_ client: Int32) -> Bool {
    var byte: UInt8 = 0
    return recv(client, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0
  }

  private static func handle(_ request: [String: Any], _ model: Model, client: Int32,
                             _ reply: @escaping ([String: Any]) -> Void) throws {
    switch request["cmd"] as? String {
    case "ping":
      reply(["ok": true])
    case "fresh":
      let name = (request["engine"] as? String).flatMap(EngineName.init(rawValue:))
      guard onMain({ MainActor.assumeIsolated { model.startFresh(name) } }) else { throw fail("Scuba is busy.") }
      reply(["ok": true])
    case "screen":
      let screen = try readScreenNow(app: request["app"] as? String, region: region(request["region"]), exclude: overlayWindowIDs())
      var out: [String: Any] = ["ok": true, "text": describeScreen(screen, region: region(request["region"]))]
      if let image = (screen["image"] as? String).flatMap({ Data(base64Encoded: $0) }) {
        let path = (request["image"] as? String)
          ?? FileManager.default.temporaryDirectory.appendingPathComponent("scuba-screen.jpg").path
        try image.write(to: URL(fileURLWithPath: path))
        out["image"] = path
      } else if let problem = screen["imageError"] as? String {
        out["imageError"] = problem
      }
      reply(out)
    case "act":
      let actions = (request["actions"] as? [[String: Any]]) ?? []
      guard !actions.isEmpty else { throw fail("No actions.") }
      _ = startTakeover()
      defer { _ = stopTakeover(); hudClear() }
      var result = try guiAction(["actions": actions, "hud": true])
      result["ok"] = result["failedAt"] == nil
      reply(result)
    // "job" is "do" for another app, with rules. It has its own name so a Scuba from before rules refuses it.
    case "do", "job":
      let rules = request["cmd"] as? String == "job" ? try Rules(request["rules"]) : nil
      guard let task = request["task"] as? String, !task.isEmpty else { throw fail("Say what to do.") }
      let name = (request["engine"] as? String).flatMap(EngineName.init(rawValue:)) ?? Config.load().engineName
      let done = DispatchSemaphore(value: 0)
      let started = Started()
      Task.detached {
        defer { done.signal() }
        guard let job = await model.start(task, name: name, app: request["app"] as? String,
          selection: region(request["region"]), rules: rules, report: { reply(["status": $0]) }) else {
          reply(["ok": false, "error": "Scuba is already in use."])
          return
        }
        started.job = job
        let outcome = await job.value
        reply(["ok": outcome.ok, "result": outcome.result, "stopped": outcome.stopped, "steps": outcome.steps, "seconds": outcome.seconds,
               "timings": outcome.timings])
      }
      while done.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
        if hungUp(client), let job = started.job { Task { @MainActor in model.stop(job) } }
      }
    default:
      throw fail("Unknown command.")
    }
  }
}
