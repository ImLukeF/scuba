import AppKit
import FoundationModels

/// Classify partial speech locally. No screen content, tools or executable
/// arguments go to the language model. Only a finished, matching turn may act.
final class Prediction {
  typealias Classify = @Sendable (String) async -> Bool
  private let classify: Classify
  private let lock = NSLock()
  private var generation = 0
  private var work: Task<Void, Never>?
  private var draft = ""
  private var ready: String?

  init(classify: @escaping Classify = { text in
    guard let name = Prediction.candidate(text), LocalApplication.find(name) != nil else { return false }
    return await Prediction.isActivation(text)
  }) {
    self.classify = classify
  }

  static func candidate(_ request: String) -> String? {
    let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.count <= 80 else { return nil }
    let phrase = text.hasSuffix(".") ? text.dropLast() : text[...]
    let parts = phrase.split(separator: " ", maxSplits: 1)
    guard parts.count == 2, parts[0].allSatisfy(\.isLetter),
          parts[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }) else { return nil }
    return String(parts[1])
  }

  private static let instructions = """
    Select the exact tool matching the user's intent, focusing on the verb. Output the tool name ONLY. Available tools:
    launch: open the named app or bring it forward
    scrollDown: viewport down
    scrollUp: viewport up
    search: locate or find content
    read: show or explain content
    play: control playback
    close: hide, exit or remove
    navigate: history, links or other destinations
    other: other goals, multi-step requests, negations or questions.
    """

  static func warm() {
    guard #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable else { return }
    LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions).prewarm()
  }

  static func isActivation(_ text: String) async -> Bool {
    guard #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable else { return false }
    let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
    let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 8)
    let phrase = text.hasSuffix(".") ? String(text.dropLast()) : text
    let result = try? await session.respond(to: "User: \(phrase)\nTool:", options: options)
    return result?.content.trimmingCharacters(in: .whitespacesAndNewlines) == "launch"
  }

  func update(_ text: String) {
    lock.withLock {
      guard draft != text else { return }
      invalidate()
      draft = text
      guard let name = Self.candidate(text) else { return }
      let token = generation
      work = Task.detached(priority: .userInitiated) { [weak self, classify] in
        guard !Task.isCancelled, await classify(text), !Task.isCancelled, let self else { return }
        self.lock.withLock {
          if token == self.generation { self.ready = name }
        }
      }
    }
  }

  func take(_ final: String) -> String? {
    lock.withLock {
      guard final == draft else { return nil }
      defer { invalidate() }
      return ready
    }
  }

  func cancel() { lock.withLock { invalidate() } }

  private func invalidate() {
    generation += 1
    work?.cancel()
    work = nil
    draft = ""
    ready = nil
  }
}

enum LocalApplication {
  case running(NSRunningApplication)
  case installed(URL)

  static func find(_ name: String) -> Self? {
    let running = regularApps().filter { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }
    if !running.isEmpty { return running.count == 1 ? .running(running[0]) : nil }
    // No fuzzy lookup, paths, URLs, or model-generated app names.
    let matches = applicationFolders.compactMap { folder -> URL? in
      let url = URL(fileURLWithPath: folder).appendingPathComponent(name).appendingPathExtension("app")
      guard let bundle = Bundle(url: url), bundle.bundleIdentifier != nil,
            bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL"
      else { return nil }
      return url
    }
    return matches.count == 1 ? .installed(matches[0]) : nil
  }

  func activate() -> Bool {
    guard !Task.isCancelled, !isTakeoverTripped() else { return false }
    beginActionWindow()
    defer { endActionWindow() }
    let app: NSRunningApplication
    switch self {
    case .running(let existing):
      guard !existing.isTerminated else { return false }
      bringForward(existing)
      app = existing
    case .installed(let url):
      guard let opened = launch(url) else { return false }
      app = opened
    }
    return waitUntil(seconds: 0.6) { frontmost()?.processIdentifier == app.processIdentifier }
  }
}
