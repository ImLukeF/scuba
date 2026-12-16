import AppKit

/// An annotation in global, top-left-origin display points, tied to the frame the engine saw.
struct ScreenCard: Equatable, Codable {
  let text: String
  let point: CGPoint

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
    return cards.prefix(8).compactMap { item in
      guard let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty, let x = item["x"] as? Double, let y = item["y"] as? Double,
            x.isFinite, y.isFinite, x >= 0, y >= 0, x <= Double(width), y <= Double(height) else { return nil }
      let point = CGPoint(x: bounds.minX + min(x * bounds.width / Double(width), bounds.width - 0.5),
                          y: bounds.minY + min(y * bounds.height / Double(height), bounds.height - 0.5))
      return ScreenCard(text: String(text.prefix(500)), point: point)
    }
  }

  /// Anchor the centre of the card on the requested point. Prefer the nearest free space at edges or overlaps.
  static func frame(at point: CGPoint, size: CGSize, in area: CGRect, avoiding occupied: [CGRect]) -> CGRect {
    func fit(_ origin: CGPoint) -> CGRect {
      CGRect(x: max(area.minX, min(origin.x.rounded(), area.maxX - size.width)),
             y: max(area.minY, min(origin.y.rounded(), area.maxY - size.height)),
             width: size.width, height: size.height)
    }
    let wanted = fit(CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2))
    let obstacles = occupied.map { $0.insetBy(dx: -6, dy: -6) }
    guard obstacles.contains(where: wanted.intersects) else { return wanted }
    let xs = [wanted.minX] + obstacles.flatMap { [$0.minX - size.width, $0.maxX] }
    let ys = [wanted.minY] + obstacles.flatMap { [$0.minY - size.height, $0.maxY] }
    var best = wanted
    var distance = CGFloat.infinity
    for x in xs {
      for y in ys {
        let option = fit(CGPoint(x: x, y: y))
        let delta = hypot(option.midX - point.x, option.midY - point.y)
        if delta < distance && !obstacles.contains(where: option.intersects) {
          best = option
          distance = delta
        }
      }
    }
    return best
  }
}

/// The text Scuba has put on screen. Notes you asked for stay until you ask for them to go, whatever else Scuba
/// does, and are saved so they come back after Scuba quits. Hints Scuba added itself go at your next request.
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

  /// Takes the hints off; true when there were some.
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

/// These windows never activate, receive clicks, or become part of the next model input.
@MainActor
final class ScreenCardPanel: NSPanel {
  private let label = NSTextField(wrappingLabelWithString: "")

  init() {
    super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    level = .statusBar
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    ignoresMouseEvents = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    let material = NSVisualEffectView()
    material.material = .popover
    material.state = .active
    material.blendingMode = .behindWindow
    material.wantsLayer = true
    material.layer?.cornerRadius = 12
    material.layer?.masksToBounds = true
    label.font = .systemFont(ofSize: 15, weight: .medium)
    label.textColor = .labelColor
    label.maximumNumberOfLines = 8
    label.lineBreakMode = .byWordWrapping
    material.addSubview(label)
    contentView = material
  }

  func place(_ card: ScreenCard, at point: CGPoint, in area: CGRect, avoiding occupied: [CGRect]) {
    label.stringValue = card.text
    let width = min(310, area.width - 26)
    let measured = label.sizeThatFits(NSSize(width: width, height: 1000))
    let size = CGSize(width: min(width, ceil(measured.width)) + 26, height: min(158, ceil(measured.height)) + 20)
    setFrame(ScreenCard.frame(at: point, size: size, in: area, avoiding: occupied), display: true)
    label.frame = CGRect(origin: .zero, size: size).insetBy(dx: 13, dy: 10)
  }
}
