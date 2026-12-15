import Foundation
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
    guard let name = Prediction.candidate(text), OpenTarget.named(name) != nil else { return false }
    return await Prediction.isActivation(text)
  }) {
    self.classify = classify
  }

  // Speech recognition frequently adds a full stop in its final callback.
  // Preserve every word and question mark when matching the completed command.
  private static func phrase(_ request: String) -> String {
    let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.hasSuffix(".") ? String(text.dropLast()) : text
  }

  static func candidate(_ request: String) -> String? {
    let phrase = phrase(request)
    guard phrase.count <= 80 else { return nil }
    let parts = phrase.split(separator: " ", maxSplits: 1)
    guard parts.count == 2, parts[0].allSatisfy(\.isLetter),
          parts[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }) else { return nil }
    return String(parts[1])
  }

  private static let instructions = """
    Select the exact tool matching the user's intent, focusing on the verb. Output the tool name ONLY. Available tools:
    launch: open one named app or folder, or bring the named app forward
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
    let result = try? await session.respond(to: "User: \(phrase(text))\nTool:", options: options)
    return result?.content.trimmingCharacters(in: .whitespacesAndNewlines) == "launch"
  }

  func update(_ text: String) {
    lock.withLock {
      guard draft != Self.phrase(text) else { return }
      invalidate()
      draft = Self.phrase(text)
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
      guard Self.phrase(final) == draft else { return nil }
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
