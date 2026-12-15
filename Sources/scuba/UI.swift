// What you see: a small pill at the top of the screen that listens (or takes typing), and cards under it that say what
// Scuba is doing and what it found. Tap Right Option to start; Escape twice stops it mid-task.
import AppKit
import SwiftUI

struct Card: Identifiable, Equatable {
  enum Kind { case working, result, problem }
  let id = UUID()
  var text: String
  var kind: Kind
}

@MainActor
final class Model: ObservableObject {
  enum Phase { case hidden, listening, typing, working, done }

  @Published var phase: Phase = .hidden
  @Published var words = ""
  @Published var cards: [Card] = []
  @Published var region: Region?
  @Published var engineName: EngineName = Config.load().engineName

  private let listener = Listener()
  private var work: Task<Void, Never>?
  private var hideTimer: Timer?
  var show: (() -> Void)?
  var hide: (() -> Void)?

  init() {
    listener.onWords = { [weak self] words in self?.words = words }
    listener.onEnd = { [weak self] words in
      guard let self, self.phase == .listening else { return }
      let said = words.trimmingCharacters(in: .whitespacesAndNewlines)
      if said.isEmpty { self.phase = .typing } else { self.submit(said) }
    }
    listener.onProblem = { [weak self] problem in
      guard let self else { return }
      self.phase = .typing
      self.cards = [Card(text: problem, kind: .problem)]
    }
  }

  /// Right Option: open and listen; while listening, finish now; while working, leave it be.
  func hotkey() {
    switch phase {
    case .hidden, .done: open(listening: true)
    case .listening: listener.stop()
    case .typing: open(listening: true)
    case .working: break
    }
  }

  func open(listening: Bool) {
    hideTimer?.invalidate()
    engineName = Config.load().engineName
    engine(engineName).warm(system: loopSystem)
    words = ""
    if phase == .done || phase == .hidden { cards = [] }
    phase = listening ? .listening : .typing
    show?()
    if listening { listener.start() }
  }

  func submit(_ text: String) {
    let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !task.isEmpty else { return }
    listener.cancel()
    words = task
    phase = .working
    let region = self.region
    self.region = nil
    cards = [Card(text: "Looking", kind: .working)]
    let name = engineName
    work = Task.detached { [weak self] in
      let outcome = await runTask(task, engineName: name, region: region, exclude: { overlayWindowIDs() }) { status in
        Task { @MainActor in self?.update(status) }
      }
      await MainActor.run { self?.finish(outcome) }
    }
  }

  private func update(_ status: String) {
    guard phase == .working, !status.isEmpty else { return }
    if let last = cards.indices.last, cards[last].kind == .working {
      if cards[last].text != status {
        cards[last].kind = .result
        cards.append(Card(text: status, kind: .working))
      }
    } else {
      cards.append(Card(text: status, kind: .working))
    }
    cards = Array(cards.suffix(4))
  }

  private func finish(_ outcome: Outcome) {
    work = nil
    cards.removeAll { $0.kind == .working }
    cards = Array(cards.suffix(2))
    cards.append(Card(text: outcome.result, kind: outcome.ok ? .result : .problem))
    phase = .done
    hideTimer?.invalidate()
    hideTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
      Task { @MainActor in if self?.phase == .done { self?.close() } }
    }
  }

  /// Stops whatever is happening and hides.
  func close() {
    hideTimer?.invalidate()
    listener.cancel()
    work?.cancel()
    work = nil
    phase = .hidden
    region = nil
    hide?()
  }

  /// Escape: stop the task if one is running, otherwise hide.
  func escape() {
    if phase == .working {
      work?.cancel()
      tripTakeover(reason: "escape")
    } else {
      close()
    }
  }

  func pickRegion() {
    listener.cancel()
    hide?()
    RegionPicker.shared.pick { [weak self] region in
      guard let self else { return }
      self.region = region
      self.open(listening: true)
    }
  }
}

// MARK: - The look

struct Overlay: View {
  @ObservedObject var model: Model
  @FocusState private var focused: Bool
  @State private var typed = ""

  var body: some View {
    VStack(spacing: 8) {
      pill
      ForEach(model.cards) { card in CardView(card: card) }
      Spacer(minLength: 0)
    }
    .frame(width: 460)
    .padding(.top, 8)
    .animation(.easeOut(duration: 0.18), value: model.cards)
    .onChange(of: model.phase) { _, phase in
      if phase == .typing { typed = model.words; focused = true }
    }
    .onExitCommand { model.escape() }
  }

  private var pill: some View {
    HStack(spacing: 10) {
      Circle()
        .fill(model.phase == .listening ? Color.red : Color.primary.opacity(0.5))
        .frame(width: 8, height: 8)
        .modifier(Pulse(active: model.phase == .listening || model.phase == .working))
      if model.phase == .typing {
        TextField("Ask or tell Scuba to do something", text: $typed)
          .textFieldStyle(.plain)
          .focused($focused)
          .onSubmit { model.submit(typed) }
      } else {
        Text(pillText)
          .lineLimit(1)
          .truncationMode(.head)
          .foregroundStyle(model.words.isEmpty ? .secondary : .primary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
          .onTapGesture { if model.phase != .working { model.phase = .typing } }
      }
      if let region = model.region {
        Text("\(Int(region.width))×\(Int(region.height))")
          .font(.caption.monospacedDigit())
          .padding(.horizontal, 6).padding(.vertical, 2)
          .background(Capsule().fill(Color.primary.opacity(0.08)))
      }
      Button { model.pickRegion() } label: { Image(systemName: "viewfinder") }
        .buttonStyle(.plain)
        .help("Ask about part of the screen")
        .disabled(model.phase == .working)
      Button { model.escape() } label: {
        Image(systemName: model.phase == .working ? "stop.fill" : "xmark")
          .font(.system(size: 10, weight: .semibold))
          .frame(width: 22, height: 22)
          .background(Circle().fill(Color.primary.opacity(0.1)))
      }
      .buttonStyle(.plain)
      .help(model.phase == .working ? "Stop (Escape twice)" : "Close")
    }
    .font(.system(size: 14))
    .padding(.leading, 14).padding(.trailing, 8).frame(height: 40)
    .background(Capsule().fill(.regularMaterial))
    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
  }

  private var pillText: String {
    switch model.phase {
    case .listening: return model.words.isEmpty ? "Listening…" : model.words
    case .working: return model.words
    case .done: return model.words.isEmpty ? "Done" : model.words
    default: return model.words
    }
  }
}

struct CardView: View {
  let card: Card

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      if card.kind == .working {
        Circle().fill(Color.primary.opacity(0.7)).frame(width: 7, height: 7).modifier(Pulse(active: true))
      }
      Text(card.text)
        .font(.system(size: card.kind == .working ? 14 : 15))
        .foregroundStyle(card.kind == .problem ? .secondary : .primary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial))
    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
    .transition(.opacity.combined(with: .move(edge: .top)))
  }
}

struct Pulse: ViewModifier {
  let active: Bool
  @State private var dim = false

  func body(content: Content) -> some View {
    content
      .opacity(active && dim ? 0.3 : 1)
      .animation(active ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : .default, value: dim)
      .onAppear { dim = true }
  }
}

// MARK: - Windows

/// A panel that takes typing without bringing Scuba to the front, like Spotlight.
final class KeyPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

private var shownWindowIDs: [Int] = []
private let shownLock = NSLock()

/// Scuba's own windows, left out of every screenshot.
func overlayWindowIDs() -> [Int] {
  shownLock.lock()
  defer { shownLock.unlock() }
  return shownWindowIDs
}

func noteOverlayWindows(_ ids: [Int]) {
  shownLock.lock()
  shownWindowIDs = ids.filter { $0 > 0 }
  shownLock.unlock()
}

@MainActor
final class OverlayWindow {
  let panel: KeyPanel
  let model: Model

  init(model: Model) {
    self.model = model
    panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 560),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = false
    let host = NSHostingView(rootView: Overlay(model: model))
    host.frame = panel.contentRect(forFrameRect: panel.frame)
    panel.contentView = host
    model.show = { [weak self] in self?.show() }
    model.hide = { [weak self] in self?.hide() }
  }

  func show() {
    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
    let area = screen.visibleFrame
    panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.maxY - panel.frame.height - 6))
    panel.orderFrontRegardless()
    panel.makeKey()
    noteOverlayWindows([panel.windowNumber])
  }

  func hide() {
    panel.orderOut(nil)
  }
}

// MARK: - Picking part of the screen

@MainActor
final class RegionPicker {
  static let shared = RegionPicker()
  private var windows: [NSWindow] = []
  private var done: ((Region?) -> Void)?

  func pick(_ done: @escaping (Region) -> Void) {
    self.done = { region in if let region { done(region) } }
    windows = NSScreen.screens.map { screen in
      let window = KeyPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      window.isOpaque = false
      window.backgroundColor = .clear
      window.level = .screenSaver
      window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      window.isReleasedWhenClosed = false
      window.contentView = RegionView(frame: NSRect(origin: .zero, size: screen.frame.size)) { [weak self] rect in
        self?.finish(rect.map { RegionPicker.toScreen($0, in: window) })
      }
      window.setFrame(screen.frame, display: true)
      window.orderFrontRegardless()
      return window
    }
    windows.first { $0.frame.contains(NSEvent.mouseLocation) }?.makeKey()
    NSCursor.crosshair.push()
  }

  private func finish(_ region: Region?) {
    NSCursor.pop()
    for window in windows { window.orderOut(nil) }
    windows = []
    let done = self.done
    self.done = nil
    // Let the picker's windows leave the screen before anything is captured.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { done?(region) }
  }

  /// A rect in a window's view to screen points with a top-left origin, the space the screen reader uses.
  static func toScreen(_ rect: NSRect, in window: NSWindow) -> Region {
    let onScreen = window.convertToScreen(rect)
    let top = NSScreen.screens[0].frame.maxY
    return CGRect(x: onScreen.minX, y: top - onScreen.maxY, width: onScreen.width, height: onScreen.height)
  }
}

final class RegionView: NSView {
  private var start: NSPoint?
  private var current: NSPoint?
  private let picked: (NSRect?) -> Void

  init(frame: NSRect, picked: @escaping (NSRect?) -> Void) {
    self.picked = picked
    super.init(frame: frame)
  }

  required init?(coder: NSCoder) { fatalError() }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  private var selection: NSRect? {
    guard let start, let current else { return nil }
    return NSRect(x: min(start.x, current.x), y: min(start.y, current.y), width: abs(start.x - current.x), height: abs(start.y - current.y))
  }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.black.withAlphaComponent(0.18).setFill()
    bounds.fill()
    guard let selection else { return }
    NSColor.clear.setFill()
    selection.fill(using: .copy)
    NSColor.white.withAlphaComponent(0.9).setStroke()
    let border = NSBezierPath(roundedRect: selection, xRadius: 6, yRadius: 6)
    border.lineWidth = 2
    border.stroke()
  }

  override func mouseDown(with event: NSEvent) {
    start = convert(event.locationInWindow, from: nil)
    current = start
    needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    current = convert(event.locationInWindow, from: nil)
    needsDisplay = true
  }

  override func mouseUp(with event: NSEvent) {
    current = convert(event.locationInWindow, from: nil)
    if let selection, selection.width > 8, selection.height > 8 { picked(selection) } else { picked(nil) }
  }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { picked(nil) } else { super.keyDown(with: event) }
  }
}

// MARK: - The app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let model = Model()
  var overlay: OverlayWindow?
  var status: NSStatusItem?
  let server = Server()

  func applicationDidFinishLaunching(_ notification: Notification) {
    overlay = OverlayWindow(model: model)
    onMacEvent = { [weak self] event in
      let kind = event["event"] as? String
      DispatchQueue.main.async {
        guard let self else { return }
        if kind == "hotkey" { self.model.hotkey() }
        if kind == "takeover", self.model.phase == .working { self.model.escape() }
      }
    }
    _ = startHotkey()
    makeMenu()
    server.start()
    if !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess() { askPermissions() }
  }

  func applicationWillTerminate(_ notification: Notification) {
    server.stop()
    stopEngines()
  }

  private func makeMenu() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "water.waves", accessibilityDescription: "Scuba")
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    status = item
  }

  @objc func ask() { model.open(listening: true) }
  @objc func askType() { model.open(listening: false) }
  @objc func askRegion() { model.pickRegion() }
  @objc func quit() { NSApp.terminate(nil) }

  @objc func choose(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String else { return }
    var config = Config.load()
    config.engine = name
    config.save()
    model.engineName = config.engineName
  }

  @objc func askPermissions() {
    _ = requestPermission("accessibility")
    _ = requestPermission("screenRecording")
  }

  @objc func setKey() {
    let alert = NSAlert()
    alert.messageText = "Gemini API key"
    alert.informativeText = "Kept in your login Keychain."
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    alert.accessoryView = field
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    NSApp.activate(ignoringOtherApps: true)
    alert.window.initialFirstResponder = field
    if alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty { _ = Config.setGeminiKey(field.stringValue) }
  }
}

extension AppDelegate: NSMenuDelegate {
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    let config = Config.load()
    menu.addItem(withTitle: "Ask (tap Right Option)", action: #selector(ask), keyEquivalent: "").target = self
    menu.addItem(withTitle: "Type a Request", action: #selector(askType), keyEquivalent: "").target = self
    menu.addItem(withTitle: "Ask About Part of the Screen", action: #selector(askRegion), keyEquivalent: "").target = self
    menu.addItem(.separator())
    let engines = NSMenuItem(title: "Engine", action: nil, keyEquivalent: "")
    let list = NSMenu()
    for name in EngineName.allCases {
      let model = config.model(for: name)
      let item = NSMenuItem(title: name.title + (model.isEmpty ? "" : " · \(model)"), action: #selector(choose(_:)), keyEquivalent: "")
      item.representedObject = name.rawValue
      item.state = config.engineName == name ? .on : .off
      item.target = self
      list.addItem(item)
    }
    engines.submenu = list
    menu.addItem(engines)
    menu.addItem(withTitle: Config.geminiKey() == nil ? "Add Gemini Key…" : "Change Gemini Key…", action: #selector(setKey), keyEquivalent: "").target = self
    if !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess() {
      menu.addItem(withTitle: "Allow Screen and Control…", action: #selector(askPermissions), keyEquivalent: "").target = self
    }
    menu.addItem(.separator())
    menu.addItem(withTitle: "Quit Scuba", action: #selector(quit), keyEquivalent: "q").target = self
  }
}

func runApp() {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  let delegate = MainActor.assumeIsolated { AppDelegate() }
  app.delegate = delegate
  withExtendedLifetime(delegate) { app.run() }
}
