// The engine's side of the conversation: short commands, one a line ("click e12", "type Ada"), each run the moment its
// line ends. Short commands are what make Scuba quick: a click costs the engine a few letters.
import Foundation

/// How a reply ends.
enum Ending: Equatable {
  case look
  case done
  case answer(String)
}

/// Reads a reply as it streams: each command as soon as its line ends, and typing word by word as it's written.
struct ReplyReader {
  private(set) var actions: [[String: Any]] = []
  private(set) var commands: [String] = []
  private(set) var notes: [[String: Any]] = []
  private(set) var removeNotes: [String] = []
  private(set) var hints: [[String: Any]] = []
  private(set) var ending: Ending?
  /// The line still being written.
  private var line = ""
  /// How much of the open line has been typed already.
  private var typed = 0

  var isEmpty: Bool { commands.isEmpty && line.isEmpty && ending == nil }

  mutating func add(_ piece: String) {
    for character in piece {
      if case .answer(let text) = ending { ending = .answer(text + String(character)) }
      else if character.isNewline { endLine() }
      else { line.append(character) }
    }
    typeAhead()
  }

  /// The reply is over, so its last line is too.
  mutating func finish() {
    endLine()
    guard case .answer(let text) = ending else { return }
    var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
    // An answer is an ending already; a "done" under it isn't part of what the user reads.
    if lines.count > 1, ["done", "look"].contains(lines.last) { lines.removeLast() }
    ending = .answer(lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private static func typing(_ line: String) -> (rest: Substring, submit: Bool)? {
    for (verb, submit) in [("type ", false), ("enter ", true)] where line.hasPrefix(verb) { return (line.dropFirst(verb.count), submit) }
    return nil
  }

  private static func unescaped(_ text: Substring) -> String { text.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t") }

  /// Types the whole words of an open `type` line, leaving the one still being written.
  private mutating func typeAhead() {
    guard ending == nil, let (rest, _) = Self.typing(line) else { return }
    let fresh = rest.dropFirst(typed)
    guard let space = fresh.lastIndex(of: " "), space > fresh.startIndex else { return }
    run(["type": "type", "text": Self.unescaped(fresh[..<space])])
    typed += fresh[..<space].count
  }

  private mutating func run(_ action: [String: Any]) {
    var action = action
    action["command"] = commands.count
    actions.append(action)
  }

  private static let verbs: Set<String> = [
    "click", "double", "right", "type", "enter", "fill", "pick", "key", "open", "wait", "scroll", "drag", "watch",
  ]

  private mutating func endLine() {
    defer { line = ""; typed = 0 }
    if let (rest, submit) = Self.typing(line), ending == nil {
      run(["type": "type", "text": Self.unescaped(rest.dropFirst(typed)), "submit": submit])
      commands.append(line)
      return
    }
    let text = line.trimmingCharacters(in: .whitespaces)
    guard ending == nil, !text.isEmpty, !text.hasPrefix("```") else { return }
    let verb = String(text.prefix { !$0.isWhitespace })
    var rest = text.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
    // "double click e4" means "double e4".
    if ["double", "right"].contains(verb), rest.hasPrefix("click ") { rest = String(rest.dropFirst("click ".count)) }
    switch verb {
    case "look": ending = .look
    case "done": ending = .done
    case "answer": ending = .answer(rest + "\n")
    case "note": notes.append(Self.placed(rest))
    case "hint": hints.append(Self.placed(rest))
    case "unnote": removeNotes.append(rest)
    case _ where Self.verbs.contains(verb):
      run(Self.action(verb, rest))
      commands.append(text)
    default: break  // Thinking aloud, like "saw the event on 17 December".
    }
  }

  private static func numbers(_ text: String) -> [Double]? {
    let parts = text.split { $0 == " " || $0 == "," }
    let found = parts.compactMap { Double($0) }
    return found.count == parts.count ? found : nil
  }

  private static func isRef(_ text: some StringProtocol) -> Bool { text.first == "e" && text.count > 1 && text.dropFirst().allSatisfy(\.isNumber) }

  private static func unquoted(_ text: String) -> String {
    text.count > 1 && text.hasPrefix("\"") && text.hasSuffix("\"") ? String(text.dropFirst().dropLast()) : text
  }

  /// "420 230 Best price"
  private static func placed(_ text: String) -> [String: Any] {
    let parts = text.split(separator: " ", maxSplits: 2)
    guard parts.count == 3, let x = Double(parts[0]), let y = Double(parts[1]) else { return [:] }
    return ["x": x, "y": y, "text": unquoted(String(parts[2]))]
  }

  private static func area(_ numbers: ArraySlice<Double>) -> [String: Any] {
    Dictionary(uniqueKeysWithValues: zip(["x", "y", "w", "h"], numbers))
  }
  /// What a command asks for, as the action that does it.
  static func action(_ verb: String, _ rest: String) -> [String: Any] {
    let words = rest.split(separator: " ", maxSplits: 1).map(String.init)
    let spot = numbers(rest)
    switch verb {
    case "click", "double", "right":
      var target: [String: Any] = ["type": "click_text", "text": unquoted(rest)]
      if isRef(rest) { target = ["type": "click_ref", "ref": rest] }
      else if let spot, spot.count == 2 { target = ["type": "click", "x": spot[0], "y": spot[1]] }
      if verb == "double" { target["count"] = 2 }
      if verb == "right" { target["button"] = "right" }
      return target
    case "fill", "pick":
      var field: [String: Any] = ["type": verb]
      var what = words.count > 1 ? words[1] : ""
      if rest.hasPrefix("\""), let end = rest.dropFirst().firstIndex(of: "\"") {
        field["name"] = String(rest[rest.index(after: rest.startIndex)..<end])
        what = rest[rest.index(after: end)...].trimmingCharacters(in: .whitespaces)
      } else {
        field["ref"] = words.first ?? ""
      }
      field[verb == "fill" ? "text" : "option"] = verb == "fill" ? unescaped(what[...]) : unquoted(what)
      return field
    case "key": return ["type": "key", "combo": rest]
    case "open":
      let parts = rest.components(separatedBy: " | ")
      return parts.count == 2 ? ["type": "open", "target": unquoted(parts[0]), "app": parts[1]] : ["type": "open", "target": unquoted(rest)]
    case "scroll":
      guard let spot, let last = spot.last else { break }
      return spot.count == 3 ? ["type": "scroll", "x": spot[0], "y": spot[1], "dy": Int(last)] : ["type": "scroll", "dy": Int(last)]
    case "drag":
      var drag: [String: Any] = ["type": "drag"]
      var parts = rest.split { $0 == " " || $0 == "," }.map(String.init)[...]
      for end in ["from", "to"] {
        guard let first = parts.popFirst() else { break }
        if isRef(first) { drag[end + "Ref"] = first; continue }
        guard let x = Double(first), let y = parts.popFirst().flatMap(Double.init) else { break }
        drag[end + "X"] = x
        drag[end + "Y"] = y
      }
      return drag
    case "wait":
      if rest.isEmpty { return ["type": "wait"] }
      if let spot, spot.count == 1 { return ["type": "wait", "ms": Int(spot[0])] }
      if words.first == "app", words.count > 1 { return ["type": "wait_for", "app": unquoted(words[1])] }
      if let spot = words.first == "change" ? numbers(words.count > 1 ? words[1] : "") : spot {
        var wait: [String: Any] = spot.count >= 4 ? area(spot.prefix(4)) : [:]
        wait["type"] = "wait_for_change"
        if spot.count == 1 || spot.count == 5 { wait["seconds"] = spot.last }
        return wait
      }
      return ["type": "wait_for", "text": unquoted(rest)]
    case "watch":
      guard let spot, let first = spot.first else { break }
      var watch = area(spot.dropFirst().prefix(4))
      watch["type"] = "watch"
      watch["seconds"] = first
      return watch
    default: break
    }
    return ["type": "unknown", "text": "\(verb) \(rest)"]
  }
}
