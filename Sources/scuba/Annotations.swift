// How notes and highlights look: text that writes itself out with a bubble leading it, its background growing with the
// words, and coloured boxes that sweep in one after another.
import AppKit

/// A window that never activates, receives clicks, or becomes part of the next model input.
@MainActor
class AnnotationPanel: NSPanel {
  init(shadow: Bool) {
    super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    level = .statusBar
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = shadow
    ignoresMouseEvents = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
  }
}

/// Text laid out once and drawn as far as it has been written.
final class WrittenText: NSView {
  static let padding = CGSize(width: 10, height: 6)
  /// Room around the card for its shadow and the bubble.
  static let margin: CGFloat = 18
  private let storage: NSTextStorage
  private let layout = NSLayoutManager()
  private let container: NSTextContainer
  /// How many characters are written so far, and how big the bubble at the end of them is, from 0 to 1.
  var written: Int { didSet { needsDisplay = true } }
  var bubble: CGFloat = 0 { didSet { needsDisplay = true } }
  var length: Int { storage.length }

  override var isFlipped: Bool { true }

  init(_ text: String, font: NSFont, colour: NSColor, widest: CGFloat) {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 3
    storage = NSTextStorage(string: text, attributes: [.font: font, .foregroundColor: colour, .paragraphStyle: style])
    container = NSTextContainer(size: CGSize(width: widest - 2 * Self.padding.width, height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    written = storage.length
    super.init(frame: .zero)
    layout.ensureLayout(for: container)
  }

  required init?(coder: NSCoder) { fatalError() }

  /// The card's size once everything is written.
  var cardSize: CGSize {
    let used = layout.usedRect(for: container)
    return CGSize(width: ceil(used.maxX) + 2 * Self.padding.width, height: ceil(used.maxY) + 2 * Self.padding.height)
  }

  override func draw(_ dirtyRect: NSRect) {
    guard written > 0 else { return }
    let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: 0, length: min(written, length)), actualCharacterRange: nil)
    var box = CGRect.null, end = CGPoint.zero
    layout.enumerateLineFragments(forGlyphRange: glyphs) { line, _, _, range, _ in
      var shown = NSIntersectionRange(range, glyphs)
      // A line break is as wide as the rest of the line; only the words count.
      let last = self.layout.characterIndexForGlyph(at: NSMaxRange(shown) - 1)
      if (self.storage.string as NSString).character(at: last) == 10 { shown.length -= 1 }
      let words = self.layout.boundingRect(forGlyphRange: shown, in: self.container)
      box = box.union(CGRect(x: 0, y: line.minY, width: words.maxX, height: words.height))
      end = CGPoint(x: words.maxX, y: words.midY)
    }
    let origin = CGPoint(x: Self.margin + Self.padding.width, y: Self.margin + Self.padding.height)
    let card = box.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -Self.padding.width, dy: -Self.padding.height)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = .black.withAlphaComponent(0.22)
    shadow.shadowBlurRadius = 9
    shadow.shadowOffset = CGSize(width: 0, height: -2)
    shadow.set()
    NSColor.textBackgroundColor.setFill()
    NSBezierPath(roundedRect: card, xRadius: 7, yRadius: 7).fill()
    NSGraphicsContext.restoreGraphicsState()
    layout.drawGlyphs(forGlyphRange: glyphs, at: origin)
    guard bubble > 0 else { return }
    let size = 13 * bubble
    let ball = CGRect(x: origin.x + end.x + 10 - size / 2, y: origin.y + end.y - size / 2, width: size, height: size)
    NSColor(srgbRed: 0.1, green: 0.62, blue: 0.95, alpha: 1).setFill()
    NSBezierPath(ovalIn: ball).fill()
    NSColor.white.withAlphaComponent(0.75).setFill()
    NSBezierPath(ovalIn: CGRect(x: ball.minX + size * 0.22, y: ball.minY + size * 0.18, width: size * 0.3, height: size * 0.3)).fill()
  }

  /// Writes the text out quickly, then lets the bubble go.
  func write(after delay: TimeInterval = 0) {
    let start = CACurrentMediaTime() + delay
    let writing = min(1.1, 0.18 + Double(length) * 0.007), resting = 0.5, going = 0.18
    written = 0
    let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self, self.window != nil else { return timer.invalidate() }
        let at = CACurrentMediaTime() - start
        self.written = at >= writing ? self.length : Int(Double(self.length) * max(0, at) / writing)
        self.bubble = at < 0 ? 0 : 1 - min(1, max(0, (at - writing - resting) / going))
        if at > writing + resting + going { timer.invalidate() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
  }
}

/// Text Scuba has put on screen.
final class ScreenCardPanel: AnnotationPanel {
  private let text: WrittenText
  /// Where the card itself is, without the room around it.
  private(set) var card = CGRect.zero

  init(_ card: ScreenCard) {
    text = WrittenText(card.text, font: .systemFont(ofSize: 17), colour: .labelColor, widest: 380)
    super.init(shadow: false)
    contentView = text
  }

  func place(at point: CGPoint, in area: CGRect, avoiding occupied: [CGRect]) {
    let size = text.cardSize
    card = ScreenCard.frame(at: point, size: CGSize(width: size.width, height: min(size.height, area.height)), in: area, avoiding: occupied)
    setFrame(card.insetBy(dx: -WrittenText.margin, dy: -WrittenText.margin), display: true)
  }

  func write() { text.write() }
}

/// A see-through coloured box over part of the screen, with what it says at the top.
final class MarkPanel: AnnotationPanel {
  private let fill = CALayer()
  private let label: WrittenText?

  init(_ card: ScreenCard) {
    let colour = ScreenCard.colours[card.colour ?? ""] ?? .systemYellow
    let size = card.size ?? .zero
    // Darker than the box on a light Mac and lighter on a dark one, so it reads either way.
    let ink = NSColor(name: nil) { look in
      let dark = look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      return colour.blended(withFraction: dark ? 0.35 : 0.4, of: dark ? .white : .black) ?? colour
    }
    label = card.text.isEmpty ? nil : WrittenText(card.text, font: .systemFont(ofSize: 13, weight: .medium), colour: ink, widest: max(60, size.width - 8))
    super.init(shadow: false)
    let view = NSView(frame: CGRect(origin: .zero, size: size))
    view.wantsLayer = true
    fill.backgroundColor = colour.withAlphaComponent(0.24).cgColor
    fill.anchorPoint = .zero
    fill.bounds = view.bounds
    view.layer?.addSublayer(fill)
    if let label {
      let wide = label.cardSize, room = WrittenText.margin
      label.frame = CGRect(x: (size.width - wide.width) / 2 - room, y: size.height - wide.height - 6 - room, width: wide.width + 2 * room, height: wide.height + 2 * room)
      view.addSubview(label)
    }
    contentView = view
  }

  /// Sweeps the colour in from the left, then writes the label.
  func write(after delay: TimeInterval) {
    let sweep = CABasicAnimation(keyPath: "bounds.size.width")
    sweep.fromValue = 0
    sweep.duration = 0.22
    sweep.beginTime = CACurrentMediaTime() + delay
    sweep.fillMode = .backwards
    sweep.timingFunction = CAMediaTimingFunction(name: .easeOut)
    fill.add(sweep, forKey: "sweep")
    label?.write(after: delay + 0.12)
  }
}
