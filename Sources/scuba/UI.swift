import AppKit
import SwiftUI

@MainActor
final class Model: ObservableObject {
  enum Phase { case idle, listening, typing, picking, working, done }

  @Published private(set) var phase: Phase = .idle
  @Published var words = ""
  @Published private(set) var answer: String?
  @Published private(set) var region: Region?
  @Published private(set) var status = ""
  var engineName: EngineName = Config.load().engineName
  var show: (() -> Void)?
  var hide: (() -> Void)?
  var renderCards: (([ScreenCard]) -> Void)?
  private var placedCards: [ScreenCard] = [] {
    didSet { if oldValue != placedCards { renderCards?(placedCards) } }
  }

  private let listener = Listener()
  private var work: Task<Outcome, Never>?
  private var hideTimer: Timer?

  init() {
    listener.onWords = { [weak self] words in self?.words = words }
    listener.onEnd = { [weak self] words in
      guard let self, self.phase == .listening else { return }
      let said = words.trimmingCharacters(in: .whitespacesAndNewlines)
      if said.isEmpty { self.typeInstead() } else { self.submit(said) }
    }
    listener.onProblem = { [weak self] problem in
      guard let self, self.phase == .listening else { return }
      self.typeInstead()
      self.answer = problem
    }
  }

  func hotkey() {
    switch phase {
    case .idle, .done, .typing: open(listening: true)
    case .listening: listener.stop()
    case .working, .picking: break
    }
  }

  func open(listening: Bool) {
    guard phase != .working, phase != .picking else { return }
    hideTimer?.invalidate()
    listener.cancel()
    engineName = Config.load().engineName
    words = ""
    placedCards = []
    answer = nil
    status = listening ? "Listening" : ""
    phase = listening ? .listening : .typing
    show?()
    let brain = engine(engineName)
    Task.detached { brain.warm(system: loopSystem) }
    if listening { listener.start() }
  }

  func typeInstead() {
    guard phase == .listening || phase == .done else { return }
    if phase == .done { open(listening: false); return }
    listener.cancel()
    phase = .typing
    show?()
  }

  func submit(_ text: String) {
    let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !task.isEmpty, phase == .typing || phase == .listening else { return }
    listener.cancel()
    _ = start(task, name: engineName, app: nil, selection: region)
  }

  func start(_ task: String, name: EngineName, app: String?, selection: Region?,
             report: ((String) -> Void)? = nil) -> Task<Outcome, Never>? {
    guard phase != .working && phase != .picking else { return nil }
    if report != nil && (phase == .typing || phase == .listening) { return nil }
    begin()
    let job = Task { [weak self] in
      let outcome = await runTask(task, engineName: name, app: app, region: selection,
        exclude: overlayWindowIDs, present: { [weak self] cards in
          guard let self, self.phase == .working, !Task.isCancelled else { return }
          self.placedCards = cards
        }) { status in
        report?(status)
        Task { @MainActor [weak self] in self?.update(status) }
      }
      self?.finish(outcome, showResult: report == nil)
      return outcome
    }
    work = job
    return job
  }

  func begin() {
    hideTimer?.invalidate()
    region = nil
    words = ""
    placedCards = []
    answer = nil
    status = "Looking"
    phase = .working
    show?()
  }

  func update(_ text: String) {
    guard phase == .working, !text.isEmpty, work?.isCancelled != true else { return }
    status = text
  }

  func finish(_ outcome: Outcome, showResult: Bool = true) {
    guard phase == .working else { return }
    let stopped = work?.isCancelled == true
    work = nil
    status = stopped ? "Stopped" : (outcome.ok ? "Done" : "Couldn’t finish")
    if stopped || !outcome.ok { placedCards = [] }
    answer = !showResult || stopped || outcome.result.isEmpty || !placedCards.isEmpty ? nil : outcome.result
    phase = .done
    hideTimer = Timer.scheduledTimer(withTimeInterval: answer == nil && placedCards.isEmpty ? 2 : 30, repeats: false) { [weak self] _ in
      Task { @MainActor in if self?.phase == .done { self?.close() } }
    }
  }

  func close() {
    hideTimer?.invalidate()
    listener.cancel()
    words = ""
    placedCards = []
    answer = nil
    status = ""
    region = nil
    phase = .idle
    show?()
  }

  func escape() {
    if phase == .working {
      placedCards = []
      status = "Stopping"
      work?.cancel()
      tripTakeover(reason: "escape")
    } else {
      close()
    }
  }

  func pickRegion() {
    guard phase != .working, phase != .picking else { return }
    hideTimer?.invalidate()
    listener.cancel()
    phase = .picking
    hide?()
    RegionPicker.shared.pick { [weak self] region in
      guard let self else { return }
      self.close()
      if let region {
        self.region = region
        self.open(listening: true)
      }
    }
  }
}

// MARK: - Windows

/// A panel that takes typing without bringing Scuba to the front, like Spotlight.
final class KeyPanel: NSPanel {
  var acceptsTyping = true
  override var canBecomeKey: Bool { acceptsTyping }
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

private final class IndicatorHost: NSHostingView<Overlay> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class OverlayWindow {
  let panel: KeyPanel
  let model: Model
  private var screen: NSScreen?
  private var cards: [ScreenCard] = []
  private var annotations: [ScreenCardPanel] = []

  init(model: Model) {
    self.model = model
    panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 42, height: 42),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = false
    panel.acceptsTyping = false
    let host = IndicatorHost(rootView: Overlay(model: model) { [weak self] size in
      self?.position(size)
    })
    host.sizingOptions = []
    panel.contentView = host
    model.show = { [weak self] in self?.show() }
    model.hide = { [weak self] in self?.hide() }
    model.renderCards = { [weak self] cards in
      self?.cards = cards
      self?.placeCards()
    }
    NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
  }

  @objc private func screensChanged() {
    if panel.isVisible { show() }
  }

  private func position(_ size: CGSize) {
    guard let area = screen?.visibleFrame, size.width > 0, size.height > 0 else { return }
    let width = ceil(size.width), height = ceil(size.height)
    let frame = NSRect(x: (area.midX - width / 2).rounded(), y: area.maxY - height,
                       width: width, height: height)
    if panel.frame != frame {
      panel.setFrame(frame, display: true)
      if !cards.isEmpty { placeCards() }
    }
  }

  func show() {
    let mouse = NSEvent.mouseLocation
    screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    position(panel.frame.size)
    let typing = model.phase == .typing
    if !typing && panel.isKeyWindow { panel.resignKey() }
    panel.acceptsTyping = typing
    panel.orderFrontRegardless()
    if typing { panel.makeKey() }
    placeCards()
  }

  private func placeCards() {
    let screens = NSScreen.screens
    guard let top = screens.first?.frame.maxY else { return }
    var occupied = [panel.frame]
    var count = 0
    for card in cards {
      let point = CGPoint(x: card.point.x, y: top - card.point.y)
      guard let display = screens.first(where: { $0.frame.insetBy(dx: -0.01, dy: -0.01).contains(point) }) else { continue }
      if annotations.count == count { annotations.append(ScreenCardPanel()) }
      let box = annotations[count]
      box.place(card, at: point, in: display.visibleFrame.insetBy(dx: 6, dy: 6), avoiding: occupied)
      if !box.isVisible { box.orderFrontRegardless() }
      occupied.append(box.frame)
      count += 1
    }
    while annotations.count > count { annotations.removeLast().orderOut(nil) }
    noteOverlayWindows([panel.windowNumber] + annotations.map { $0.windowNumber })
  }

  private func hide() {
    for annotation in annotations { annotation.orderOut(nil) }
    panel.orderOut(nil)
    noteOverlayWindows([])
  }
}

// MARK: - Picking part of the screen

@MainActor
final class RegionPicker {
  static let shared = RegionPicker()
  private var windows: [NSWindow] = []
  private var done: ((Region?) -> Void)?

  func pick(_ done: @escaping (Region?) -> Void) {
    self.done = done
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
    overlay?.show()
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
    server.start(model: model)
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
