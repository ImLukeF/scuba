import AppKit

/// An annotation in global, top-left-origin display points, tied to the frame the engine saw: text at a spot, or a
/// see-through coloured box over part of the screen.
struct ScreenCard: Equatable, Codable {
  let text: String
  /// Where its text starts, or the middle of a box.
  let point: CGPoint
  /// How big the part it colours in is; nil for plain text.
  var size: CGSize?
  var colour: String?

  static let colours: [String: NSColor] = [
    "red": .systemRed, "orange": .systemOrange, "yellow": .systemYellow, "green": .systemGreen, "blue": .systemBlue,
    "purple": .systemPurple, "pink": .systemPink, "gray": .systemGray,
  ]

  static func resolve(_ cards: [[String: Any]], screen: [String: Any], region: Region?) -> [ScreenCard] {
    guard let width = screen["width"] as? Int, let height = screen["height"] as? Int,
          width > 0, height > 0 else { return [] }
    let bounds: CGRect
    if let region {
      bounds = region
    } else {
      guard let display = screen["display"] as? [String: Any],
            let rect = display["bounds"] as? [String: Double],
            let x = rect["x"], let y = rect["y"], let w = rect["w"], let h = rect["h"] else { return [] }
      bounds = CGRect(x: x, y: y, width: w, height: h)
    }
    return cards.prefix(40).compactMap { item in
      guard let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), let x = item["x"] as? Double, let y = item["y"] as? Double,
            x.isFinite, y.isFinite, x >= 0, y >= 0, x <= Double(width), y <= Double(height) else { return nil }
      let scale = CGSize(width: bounds.width / Double(width), height: bounds.height / Double(height))
      if let w = item["w"] as? Double, let h = item["h"] as? Double {
        let box = CGRect(x: bounds.minX + x * scale.width, y: bounds.minY + y * scale.height, width: w * scale.width, height: h * scale.height)
          .intersection(bounds)
        guard box.width >= 2, box.height >= 2 else { return nil }
        return ScreenCard(text: String(text.prefix(500)), point: CGPoint(x: box.midX, y: box.midY), size: box.size, colour: item["colour"] as? String)
      }
      guard !text.isEmpty else { return nil }
      let point = CGPoint(x: bounds.minX + min(x * scale.width, bounds.width - 0.5),
                          y: bounds.minY + min(y * scale.height, bounds.height - 0.5))
      return ScreenCard(text: String(text.prefix(500)), point: point)
    }
  }

  /// The text starts at the requested point. Prefer the nearest free space at edges or overlaps.
  static func frame(at point: CGPoint, size: CGSize, in area: CGRect, avoiding occupied: [CGRect]) -> CGRect {
    func fit(_ origin: CGPoint) -> CGRect {
      CGRect(x: max(area.minX, min(origin.x.rounded(), area.maxX - size.width)),
             y: max(area.minY, min(origin.y.rounded(), area.maxY - size.height)),
             width: size.width, height: size.height)
    }
    let wanted = fit(CGPoint(x: point.x, y: point.y - size.height))
    let obstacles = occupied.map { $0.insetBy(dx: -6, dy: -6) }
    guard obstacles.contains(where: wanted.intersects) else { return wanted }
    let xs = [wanted.minX] + obstacles.flatMap { [$0.minX - size.width, $0.maxX] }
    let ys = [wanted.minY] + obstacles.flatMap { [$0.minY - size.height, $0.maxY] }
    var best = wanted
    var distance = CGFloat.infinity
    for x in xs {
      for y in ys {
        let option = fit(CGPoint(x: x, y: y))
        let delta = hypot(option.minX - wanted.minX, option.minY - wanted.minY)
        if delta < distance && !obstacles.contains(where: option.intersects) {
          best = option
          distance = delta
        }
      }
    }
    return best
  }
}

/// What Scuba has put on screen. Notes you asked for stay until you ask for them to go, whatever else Scuba
/// does, and are saved so they come back after Scuba quits. Hints and marks point at what's on screen now, so they go at
/// your next request, when you close Scuba's box, or when you clear the screen.
final class NoteBoard {
  static let shared = NoteBoard(file: Config.folder.appendingPathComponent("notes.json"))

  private struct Note: Codable { let id: String; let card: ScreenCard }
  private struct Saved: Codable { var notes: [Note] = []; var next = 1 }

  private let lock = NSLock()
  private let file: URL?
  private var saved = Saved()
  private var hints: [ScreenCard] = []

  init(file: URL? = nil) {
    self.file = file
    if let file, let data = try? Data(contentsOf: file),
       let loaded = try? JSONDecoder().decode(Saved.self, from: data) { saved = loaded }
  }

  var cards: [ScreenCard] { lock.withLock { saved.notes.map(\.card) + hints } }

  /// Adds and removes notes (ids, or "all"), adds hints, and returns everything left on screen.
  func change(adding cards: [ScreenCard], removing ids: [String], hints added: [ScreenCard] = []) -> [ScreenCard] {
    lock.withLock {
      if ids.contains(where: { $0.lowercased() == "all" }) { saved.notes.removeAll() }
      else { saved.notes.removeAll { ids.contains($0.id) } }
      for card in cards {
        saved.notes.append(Note(id: "n\(saved.next)", card: card))
        saved.next += 1
      }
      hints += added
      if let file, let data = try? JSONEncoder().encode(saved) { try? data.write(to: file, options: .atomic) }
      return saved.notes.map(\.card) + hints
    }
  }

  /// Takes everything off, notes too.
  func clear() -> [ScreenCard] {
    _ = clearHints()
    return change(adding: [], removing: ["all"])
  }

  /// Takes the hints and marks off; true when there were some.
  func clearHints() -> Bool {
    lock.withLock {
      defer { hints.removeAll() }
      return !hints.isEmpty
    }
  }

  /// The notes, for the engine, so it can remove the ones you name.
  func describe() -> String {
    lock.withLock {
      saved.notes.isEmpty ? "" : "\nNotes you've put on screen (hidden from the screenshot): "
        + saved.notes.map { "\($0.id) \"\($0.card.text)\"" }.joined(separator: "; ")
    }
  }
}
