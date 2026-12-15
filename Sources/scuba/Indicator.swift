import SwiftUI

/// A small floating target even when Scuba isn't taking input.
private struct ScubaMark: View {
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var breathing = false

  var body: some View {
    ZStack {
      Flower()
        .fill(LinearGradient(colors: [Color(red: 0.01, green: 0.78, blue: 0.87),
                                      Color(red: 0, green: 0.39, blue: 0.89)],
                             startPoint: .topLeading, endPoint: .bottomTrailing))
        .overlay(Flower().stroke(.white.opacity(0.44), lineWidth: 1.2))
        .shadow(color: .cyan.opacity(active ? 0.45 : 0.2), radius: 3)
        .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
      Image(systemName: "location.north.fill")
        .resizable().scaledToFit()
        .rotationEffect(.degrees(-45))
        .scaleEffect(0.43)
        .foregroundStyle(Color(red: 0.06, green: 0.16, blue: 0.36))
    }
    .scaleEffect(active && !reduceMotion && breathing ? 0.92 : 1)
    .animation(active && !reduceMotion ? .easeInOut(duration: 0.85).repeatForever(autoreverses: true) : nil,
               value: breathing)
    .onAppear { breathing = active }
    .onChange(of: active) { _, running in breathing = running }
  }

  private struct Flower: Shape {
    func path(in rect: CGRect) -> Path {
      var path = Path()
      let radius = min(rect.width, rect.height) / 2
      for i in 0..<120 {
        let angle = Double(i) * .pi / 60
        let lobe = 6 * angle + 1.6
        let r = radius * (0.922 + 0.092 * cos(lobe) - 0.017 * cos(2 * lobe))
        let point = CGPoint(x: rect.midX + r * cos(angle), y: rect.midY + r * sin(angle))
        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
      }
      path.closeSubpath()
      return path
    }
  }
}

struct Overlay: View {
  @ObservedObject var model: Model
  @FocusState private var focused: Bool
  let measured: (CGSize) -> Void

  var body: some View {
    VStack(spacing: 7) {
      VStack(spacing: -4) {
        Button { model.hotkey() } label: {
          let side: CGFloat = model.phase == .idle ? 32 : 56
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
      if model.listening && !model.words.isEmpty {
        Text(model.words).lineLimit(2).truncationMode(.head)
          .frame(maxWidth: 310).cardStyle()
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
    .padding(model.phase == .idle ? 5 : 8)
    .fixedSize()
    .onGeometryChange(for: CGSize.self) { $0.size } action: { measured($0) }
    .onChange(of: model.phase, initial: true) { _, phase in focused = phase == .typing }
    .onExitCommand { model.escape() }
  }

  private var pill: some View {
    HStack(spacing: 9) {
      if model.phase == .typing {
        TextField("Ask Scuba", text: $model.words)
          .textFieldStyle(.plain).focused($focused).frame(width: 240)
          .onSubmit { model.submit(model.words) }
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
          .contentShape(Rectangle())
          .onTapGesture { model.typeInstead() }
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
