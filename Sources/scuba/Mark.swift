import SwiftUI

/// Scuba's mark: deep water with bubbles rising. The bubbles drift up while it listens or works. The indicator shows
/// it as a circle; the app icon (drawn by scripts/icon.swift) as a rounded square, with `corner` its share of the side.
struct ScubaMark: View {
  let active: Bool
  var corner: CGFloat?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(paused: !active || reduceMotion)) { time in
      let moving = active && !reduceMotion
      let rise = moving ? time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4 : 0
      GeometryReader { box in
        let side = min(box.size.width, box.size.height)
        ZStack {
          let shape = corner.map { AnyShape(RoundedRectangle(cornerRadius: side * $0, style: .continuous)) }
            ?? AnyShape(Circle())
          shape
            .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.62, blue: 0.72),
                                          Color(red: 0.03, green: 0.18, blue: 0.33)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(shape.stroke(.white.opacity(0.35), lineWidth: max(1, side * 0.006)))
          ForEach(Array(Self.bubbles.enumerated()), id: \.offset) { _, bubble in
            let y = (bubble.y - rise + 1).truncatingRemainder(dividingBy: 1)
            Circle()
              .strokeBorder(.white.opacity(0.95), lineWidth: max(1, side * 0.045))
              .frame(width: side * bubble.size, height: side * bubble.size)
              .position(x: side * bubble.x, y: side * (0.2 + y * 0.62))
              .opacity(moving ? min(1, y * 5, (1 - y) * 5) : 1)
          }
        }
        .frame(width: side, height: side)
      }
    }
    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
  }

  private static let bubbles: [(x: Double, y: Double, size: Double)] = [
    (0.42, 0.78, 0.30), (0.60, 0.45, 0.21), (0.46, 0.18, 0.14),
  ]
}
