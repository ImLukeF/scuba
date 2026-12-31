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
  /// The part of the screen the engine wants to see closer in its next look.
  private(set) var closer: [String: Any]?
  /// The line still being written.
  private var line = ""
  /// How much of the open line has been typed already.
  private var typed = 0
  /// The lines of an open paste.
  private var pasting: [String]?

  var isEmpty: Bool { commands.isEmpty && line.isEmpty && ending == nil && pasting == nil }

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
    if var lines = pasting {  // Never closed, so how the reply ends is its last line.
      pasting = nil
      let last = lines.last.flatMap { ["look": Ending.look, "done": .done][$0] }
      if last != nil { lines.removeLast() }
      runPaste(lines)
      ending = last
    }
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
    guard ending == nil, pasting == nil, let (rest, _) = Self.typing(line) else { return }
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

  private mutating func runPaste(_ lines: [String]) {
    run(["type": "paste", "text": lines.joined(separator: "\n")])
    commands.append("paste (\(lines.count) lines)")
  }

  private static let verbs: Set<String> = [
    "click", "double", "right", "type", "enter", "paste", "fill", "pick", "key", "open", "wait", "move", "scroll", "drag",
    "watch", "camera", "snap", "record",
  ]

  private mutating func endLine() {
    defer { line = ""; typed = 0 }
    if let lines = pasting {
      if line.trimmingCharacters(in: .whitespaces) == "/paste" {
        pasting = nil
        runPaste(lines)
      } else { pasting = lines + [line] }
      return
    }
    if let (rest, submit) = Self.typing(line), ending == nil {
      run(["type": "type", "text": Self.unescaped(rest.dropFirst(typed)), "submit": submit])
      commands.append(line)
      return
    }
    let text = line.trimmingCharacters(in: .whitespaces)
    guard ending == nil, !text.isEmpty, !text.hasPrefix("```") else { return }
    // "shift+click" is a click with Shift held down, "middle+drag" a drag with the middle button.
    var held = text.prefix { !$0.isWhitespace }.split(separator: "+").map(String.init)
    let verb = held.popLast() ?? ""
    var rest = text.drop { !$0.isWhitespace }.trimmingCharacters(in: .whitespaces)
    // "double click e4" means "double e4".
    if ["double", "right"].contains(verb), rest.hasPrefix("click ") { rest = String(rest.dropFirst("click ".count)) }
    switch verb {
    case "look":
      ending = .look
      if let spot = Self.numbers(rest), spot.count == 4 { closer = Self.area(spot[...]) }
    case "paste" where rest.isEmpty: pasting = []
    case "done": ending = .done
    case "answer": ending = .answer(rest + "\n")
    case "note": notes.append(Self.placed(rest))
    case "hint": hints.append(Self.placed(rest))
    case "unnote": removeNotes.append(rest)
    case _ where Self.verbs.contains(verb):
      var action = Self.action(verb, rest)
      if let button = held.first(where: { ["middle", "right"].contains($0) }) { action["button"] = button }
      if !held.isEmpty { action["hold"] = held }
      run(action)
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

  /// The parts of "e4 100, 200 \"New Folder\"": split at spaces and commas, with anything in quotes kept whole.
  private static func pieces(_ text: String) -> [String] {
    var parts: [String] = [], part = "", quoted = false
    for character in text {
      if character == "\"" { quoted.toggle() }
      if !quoted, character == " " || character == "," {
        if !part.isEmpty { parts.append(part) }
        part = ""
      } else { part.append(character) }
    }
    return part.isEmpty ? parts : parts + [part]
  }

  /// "420 230 Best price"
  private static func placed(_ text: String) -> [String: Any] {
    let parts = text.split(separator: " ", maxSplits: 2)
    guard parts.count == 3, let x = Double(parts[0]), let y = Double(parts[1]) else { return [:] }
    return ["x": x, "y": y, "text": unescaped(unquoted(String(parts[2]))[...])]
  }

  /// "100 200 600 400 ~/Desktop/chart.png": which part of the screen, and where its picture goes. Either can be left out.
  private static func pictured(_ text: String) -> [String: Any] {
    let start = text.firstIndex { "~/\"".contains($0) } ?? text.endIndex
    let part = text[..<start].trimmingCharacters(in: .whitespaces)
    var found: [String: Any] = part == "window" ? ["window": true] : isRef(part) ? ["ref": part] : area((numbers(part) ?? []).prefix(4))
    let path = unquoted(String(text[start...]).trimmingCharacters(in: .whitespaces))
    if !path.isEmpty { found["path"] = path }
    return found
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
    case "paste": return ["type": "paste", "text": unescaped(rest[...])]
    case "camera": return ["type": "camera"]
    case "snap": return pictured(rest).merging(["type": "snap"]) { $1 }
    case "record":
      guard let seconds = words.first.flatMap(Double.init) else { break }
      return pictured(words.count > 1 ? words[1] : "").merging(["type": "record", "seconds": seconds]) { $1 }
    case "move":
      if isRef(rest) { return ["type": "move", "ref": rest] }
      guard let spot, spot.count == 2 else { break }
      return ["type": "move", "x": spot[0], "y": spot[1]]
    case "key": return ["type": "key", "combo": rest]
    case "open":
      let parts = rest.components(separatedBy: " | ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
      return parts.count == 2 ? ["type": "open", "target": parts[0], "app": parts[1]] : ["type": "open", "target": parts.joined(separator: " | ")]
    case "scroll":
      guard let spot, let last = spot.last else { break }
      return spot.count == 3 ? ["type": "scroll", "x": spot[0], "y": spot[1], "dy": Int(last)] : ["type": "scroll", "dy": Int(last)]
    case "drag":
      var points: [[String: Any]] = []
      var parts = pieces(rest)[...]
      while let first = parts.popFirst() {
        if first.hasPrefix("\"") { points.append(["name": unquoted(first)]); continue }
        if isRef(first) { points.append(["ref": first]); continue }
        guard let x = Double(first), let y = parts.popFirst().flatMap(Double.init) else { break }
        points.append(["x": x, "y": y])
      }
      return ["type": "drag", "points": points]
    case "wait":
      if rest.isEmpty { return ["type": "wait"] }
      if let spot, spot.count == 1 { return ["type": "wait", "ms": Int(spot[0])] }
      if words.first == "app", words.count > 1 { return ["type": "wait_for", "app": unquoted(words[1])] }
      if words.first == "sound", words.count > 1 {
        let parts = words[1].split(separator: " ").map(String.init)
        var wait: [String: Any] = ["type": "wait_for_sound", "sound": parts[0]]
        if let seconds = parts.last.flatMap(Double.init) { wait["seconds"] = seconds }
        return wait
      }
      if let spot = words.first == "change" ? numbers(words.count > 1 ? words[1] : "") : spot {
        var wait: [String: Any] = spot.count >= 4 ? area(spot.prefix(4)) : [:]
        wait["type"] = "wait_for_change"
        if spot.count == 1 || spot.count == 5 { wait["seconds"] = spot.last }
        return wait
      }
      // "Saved" 60
      if rest.hasPrefix("\""), let end = rest.lastIndex(of: "\""), let seconds = Double(rest[rest.index(after: end)...].trimmingCharacters(in: .whitespaces)) {
        return ["type": "wait_for", "text": unquoted(String(rest[...end])), "seconds": seconds]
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
