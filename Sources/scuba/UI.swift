import AppKit
import SwiftUI

// MARK: - Windows

/// A panel that takes typing without bringing Scuba to the front, like Spotlight.
final class KeyPanel: NSPanel {
  var acceptsTyping = true
  override var canBecomeKey: Bool { acceptsTyping }
  override var canBecomeMain: Bool { false }
}

private var shownWindows: (pill: Int?, notes: [Int]) = (nil, [])
private var shownViewfinder: Int?
private let shownLock = NSLock()

/// Scuba's own windows, left out of everything the engine sees.
func overlayWindowIDs() -> [Int] { shownLock.withLock { [shownWindows.pill, shownViewfinder].compactMap { $0 } + shownWindows.notes } }

func noteViewfinder(_ id: Int?) { shownLock.withLock { shownViewfinder = id } }

/// The pill, left out of pictures taken for the user too.
func overlayPillID() -> Int? { shownLock.withLock { shownWindows.pill } }

private func noteOverlayWindows(pill: Int?, notes: [Int] = []) {
  shownLock.withLock { shownWindows = (pill.flatMap { $0 > 0 ? $0 : nil }, notes.filter { $0 > 0 }) }
}

private final class IndicatorHost: NSHostingView<Overlay> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class OverlayWindow {
  let panel: KeyPanel
  let model: Model
  private var screen: NSScreen?
  private var cards = NoteBoard.shared.cards
  private var shown: [(card: ScreenCard, panel: AnnotationPanel)] = []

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
      self?.placeCards(new: true)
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

  /// Puts up what's new, takes down what's gone, and leaves the rest where it is. What comes back at launch or after
  /// hiding is just there; only something new writes itself out.
  private func placeCards(new: Bool = false) {
    let screens = NSScreen.screens
    guard let top = screens.first?.frame.maxY else { return }
    var before = shown, occupied = [panel.frame], swept = 0
    shown = []
    for card in cards {
      let point = CGPoint(x: card.point.x, y: top - card.point.y)
      guard let display = screens.first(where: { $0.frame.insetBy(dx: -0.01, dy: -0.01).contains(point) }) else { continue }
      let kept = before.firstIndex { $0.card == card }.map { before.remove(at: $0).panel }
      let box = kept ?? (card.size == nil ? ScreenCardPanel(card) : MarkPanel(card))
      if let text = box as? ScreenCardPanel {
        text.place(at: point, in: display.visibleFrame.insetBy(dx: 6, dy: 6), avoiding: occupied)
        occupied.append(text.card)
        if kept == nil, new { text.write() }
      } else if let size = card.size {
        box.setFrame(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), display: true)
        if kept == nil, new {
          (box as? MarkPanel)?.write(after: Double(swept) * 0.14)
          swept += 1
        }
      }
      if !box.isVisible { box.orderFrontRegardless() }
      shown.append((card, box))
    }
    for old in before { old.panel.orderOut(nil) }
    noteOverlayWindows(pill: panel.windowNumber, notes: shown.map(\.panel.windowNumber))
  }

  private func hide() {
    for annotation in shown { annotation.panel.orderOut(nil) }
    panel.orderOut(nil)
    noteOverlayWindows(pill: nil)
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
        if kind == "takeover", isTakeoverTripped() { self.model.escape() }
      }
    }
    for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                  NSWorkspace.sessionDidResignActiveNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(suspendSession(_:)), name: event, object: nil)
    }
    _ = startHotkey()
    makeMenu()
    server.start(model: model)
    model.warmUp()
    readyReading()
    if !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess() { askPermissions() }
  }

  @objc private func suspendSession(_ notification: Notification) {
    if model.listening || model.phase == .working { model.escape() }
  }

  func applicationWillTerminate(_ notification: Notification) {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    model.shutdown()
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

  @objc func ask() { model.hotkey() }
  @objc func toggleContinuous() {
    model.continuous.toggle()
    UserDefaults.standard.set(model.continuous, forKey: "continuousVoice")
  }
  @objc func askType() { model.open(listening: false) }
  @objc func askRegion() { model.pickRegion() }
  @objc func quit() { NSApp.terminate(nil) }

  @objc func choose(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String else { return }
    var config = Config.load()
    config.engine = name
    config.save()
    model.changeEngine()
  }

  @objc func clearScreen() { model.clearScreen() }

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
    let continuous = menu.addItem(withTitle: "Continuous Voice", action: #selector(toggleContinuous), keyEquivalent: "")
    continuous.target = self
    continuous.state = model.continuous ? .on : .off
    menu.addItem(withTitle: "Ask (Control+Space)", action: #selector(ask), keyEquivalent: "").target = self
    menu.addItem(withTitle: "Type a Request", action: #selector(askType), keyEquivalent: "").target = self
    menu.addItem(withTitle: "Ask About Part of the Screen", action: #selector(askRegion), keyEquivalent: "").target = self
    if model.hasCards { menu.addItem(withTitle: "Clear the Screen", action: #selector(clearScreen), keyEquivalent: "").target = self }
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
