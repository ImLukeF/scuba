import SwiftUI

/// Scuba's mark: deep water with bubbles rising. The bubbles drift up while it listens or works.
struct ScubaMark: View {
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(paused: !active || reduceMotion)) { time in
      let moving = active && !reduceMotion
      let rise = moving ? time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4 : 0
      GeometryReader { box in
        let side = min(box.size.width, box.size.height)
        ZStack {
          Circle()
            .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.62, blue: 0.72),
                                          Color(red: 0.03, green: 0.18, blue: 0.33)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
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

struct Overlay: View {
  @ObservedObject var model: Model
  @FocusState private var focused: Bool
  let measured: (CGSize) -> Void

  var body: some View {
    VStack(spacing: 7) {
      HStack(spacing: 6) {
        Button { model.hotkey() } label: {
          let side: CGFloat = 32
          ScubaMark(active: model.phase == .listening || model.phase == .working)
            .frame(width: side, height: side)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.phase == .listening ? "Finish speaking" : "Ask Scuba")
        .help(model.phase == .listening ? "Finish speaking" : "Ask Scuba · Right Option")
        .contextMenu {
          Button("Type a request") { model.open(listening: false) }
          Button("Select part of the screen") { model.pickRegion() }
        }
        .disabled(model.phase == .working)
        .zIndex(1)
        if model.phase != .idle { pill }
      }
      if let text = model.answer {
        let answer = Text(text)
          .textSelection(.enabled)
          .frame(width: 316, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
        ViewThatFits(in: .vertical) {
          answer
          ScrollView { answer }.frame(width: 316, height: 252)
        }
        .frame(maxHeight: 252)
        .cardStyle()
      }
    }
    .font(.system(size: 15))
    .padding(5)
    .fixedSize()
    .onGeometryChange(for: CGSize.self) { $0.size } action: { measured($0) }
    .onChange(of: model.phase, initial: true) { _, phase in focused = phase == .typing }
    .onExitCommand { model.escape() }
  }

  private var pill: some View {
    HStack(spacing: 9) {
      if model.phase == .typing {
        TextField("Ask Scuba", text: $model.typedText)
          .textFieldStyle(.plain).focused($focused).frame(width: 240)
          .onSubmit { model.submit(model.typedText) }
        Button { model.pickRegion() } label: { Image(systemName: "viewfinder") }
          .help("Select part of the screen")
      } else {
        if model.listening && model.phase == .working {
          Image(systemName: "mic.fill").foregroundStyle(.blue)
            .accessibilityLabel("Listening for another request")
        }
        Text(model.status)
          .lineLimit(1).truncationMode(.tail)
          .frame(maxWidth: 310, alignment: .leading)
          .accessibilityAddTraits(.updatesFrequently)
      }
      if !model.pending.isEmpty {
        Text("\(model.pending.count) queued")
          .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
      if let region = model.region {
        Text("\(Int(region.width))×\(Int(region.height))").font(.caption.monospacedDigit())
      }
      let running = model.phase == .listening || model.phase == .working
      Button { model.escape() } label: {
        Image(systemName: running ? "stop.fill" : "xmark")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(Color(nsColor: .windowBackgroundColor))
          .frame(width: 21, height: 21)
          .background(Color.primary, in: Circle())
      }
      .accessibilityLabel(running ? "Stop" : "Close")
      .help(running ? "Stop" : "Close")
    }
    .fixedSize(horizontal: true, vertical: false)
    .buttonStyle(.plain)
    .font(.system(size: 14, weight: .medium))
    .padding(.leading, 14).padding(.trailing, 8)
    .frame(height: 36)
    .background(.regularMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(.white.opacity(0.25)))
    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
  }
}

private extension View {
  func cardStyle() -> some View {
    padding(.horizontal, 14).padding(.vertical, 11)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.white.opacity(0.24)))
  }
}
