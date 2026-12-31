import AppKit

// Actions that find what they need on screen when they run, not on the screenshot the engine saw. With them, one
// reply can carry on past a page load, an app opening or a dialog, without stopping to look again.

/// Menus open on screen: right-click menus, dropdowns and the menu bar's. Each is a small window of its own.
func openMenus() -> [AXUIElement] {
  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
  return windows.compactMap { window in
    // A menu that's fading away has already closed.
    guard window[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)),
      (window[kCGWindowAlpha as String] as? Double ?? 0) > 0.99,
      let pid = window[kCGWindowOwnerPID as String] as? Int, !offLimits(pid_t(pid)),
      let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) else { return nil }
    var element: AXUIElement?
    AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(bounds.midX), Float(bounds.midY), &element)
    for _ in 0..<5 {
      guard let here = element else { return nil }
      if axString(ax(here, kAXRoleAttribute)) == kAXMenuRole { return here }
      element = ax(here, kAXParentAttribute).map { $0 as! AXUIElement }
    }
    return nil
  }
}

/// What can be clicked or read in a window, with any open menu's items first.
func collectWithMenus(_ window: AXUIElement?, limit: Int, budget: Double, text: Bool, maxTextLines: Int = 180) -> CollectResult {
  let menus = openMenus().flatMap { collect(window: $0, limit: limit, budget: 0.1).elements }
  let found = window.map { collect(window: $0, limit: limit, budget: budget, collectText: text, maxTextLines: maxTextLines) }
  return CollectResult(elements: Array((menus + (found?.elements ?? [])).prefix(limit)), text: found?.text ?? [], snippets: found?.snippets ?? [])
}

/// The controls and visible text of the front app's focused window and open menus, read now.
private func frontWindowNow() -> CollectResult? {
  guard let app = frontmost() else { return nil }
  _ = wakeAccessibility(app)
  return collectWithMenus(mainWindow(of: app.processIdentifier), limit: 400, budget: 0.2, text: true)
}

/// What the front app put in a control's place when it rebuilt it.
func rebuilt(_ ref: Ref) -> Ref? { frontWindowNow()?.elements.map(\.0).first(where: ref.isSame) }

/// Whether an app draws its own controls, as 3D, video and drawing apps do, leaving only the window's own buttons to list.
private func drawsItself(_ found: CollectResult?) -> Bool { (found?.elements.count ?? 0) < 5 }

/// A title in the front app's menu bar, like File.
private func menuBarItem(saying text: String) -> Ref? {
  guard let app = frontmost(), let bar = ax(AXUIElementCreateApplication(app.processIdentifier), kAXMenuBarAttribute) else { return nil }
  let titles = (ax(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? []
  guard let found = titles.first(where: { axString(ax($0, kAXTitleAttribute)).map(plain) == plain(text) }) else { return nil }
  return Ref(element: found, frame: axFrame(found) ?? .zero, role: kAXMenuBarItemRole, name: "\"\(text)\"")
}

/// Text with its typography evened out: no case, "…" the same as "...", curly quotes the same as straight ones.
private func even(_ text: String) -> String {
  let straight: [Character: Character] = ["’": "'", "‘": "'", "“": "\"", "”": "\""]
  return String(text.precomposedStringWithCompatibilityMapping.lowercased().map { straight[$0] ?? $0 })
}

/// Words as they're compared: evened out and without spaces, so "7:00 pm" finds "7:00pm".
func plain(_ text: String) -> String { even(text).filter { !$0.isWhitespace } }

/// Whether `text` says `wanted` somewhere, starting at the start of a word: "light" is in "Light mode" but not "Spotlight".
func mentions(_ text: String, _ wanted: String) -> Bool {
  if plain(text).hasPrefix(plain(wanted)) { return true }
  let whole = even(text)
  let part = even(wanted).trimmingCharacters(in: .whitespacesAndNewlines)
  var from = whole.startIndex
  while let found = whole.range(of: part, range: from..<whole.endIndex) {
    if found.lowerBound == whole.startIndex { return true }
    let before = whole[whole.index(before: found.lowerBound)]
    if !before.isLetter && !before.isNumber { return true }
    from = whole.index(after: found.lowerBound)
  }
  return false
}

/// The best match for `text`: one that says exactly that first, else the first that mentions it.
private func best<T>(_ text: String, in items: [T], exactly: Bool = false, says: (T) -> [String]) -> T? {
  let wanted = plain(text)
  guard !wanted.isEmpty else { return nil }
  let read = items.map { ($0, says($0)) }
  if let same = read.first(where: { $0.1.contains { plain($0) == wanted } }) { return same.0 }
  return exactly ? nil : read.first { $0.1.contains { mentions($0, text) } }?.0
}

/// The control whose label, value or placeholder says `text`.
private func control(saying text: String, in found: CollectResult, exactly: Bool = false) -> Ref? {
  best(text, in: found.elements, exactly: exactly) { _, item in ["label", "value", "placeholder"].compactMap { item[$0] as? String } }?.0
}

/// The same, on screen now, leaving out the dropdown it belongs to and what's inside that: a page lists a closed
/// dropdown's options squashed into its box, where clicking one only closes the menu again.
func controlNow(saying text: String, besides dropdown: AXUIElement) -> Ref? {
  guard let now = frontWindowNow() else { return nil }
  let found = control(saying: text, in: CollectResult(elements: now.elements.filter { !CFEqual($0.0.element, dropdown) }, text: []), exactly: true)
  return found.flatMap { isInside($0.element, dropdown) ? nil : $0 }
}

private func isInside(_ element: AXUIElement, _ owner: AXUIElement) -> Bool {
  var here = element
  for _ in 0..<4 {
    guard let parent = ax(here, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
    here = parent as! AXUIElement
    if CFEqual(here, owner) { return true }
  }
  return false
}

/// Everything an open menu or list offers, with what each option says.
func menuItems(under owner: AXUIElement) -> [(says: String, element: AXUIElement)] {
  var items: [(String, AXUIElement)] = []
  func walk(_ element: AXUIElement, _ depth: Int) {
    for child in (ax(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] where items.count < 500 {
      let says = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].lazy.compactMap { axString(ax(child, $0)) }.first { !$0.isEmpty }
      if let says { items.append((says, child)) }
      if depth < 3 { walk(child, depth + 1) }
    }
  }
  walk(owner, 0)
  // A closed menu can list only the choice it holds, so it counts once there's a list to choose from.
  return items.count > 1 ? items : []
}

func menuItem(saying text: String, under owner: AXUIElement) -> Ref? {
  best(text, in: menuItems(under: owner)) { [$0.says] }.map {
    Ref(element: $0.element, frame: axFrame($0.element) ?? .zero, role: kAXMenuItemRole, name: "\"\($0.says)\"")
  }
}

private func waitLimit(_ action: [String: Any], default seconds: Double) -> Double {
  min(max(Double((action["ms"] as? Int) ?? Int(seconds * 1000)) / 1000, 0.1), 10)
}

/// Words on screen that say `text`. Not everything that can be clicked is a control.
private func words(saying text: String, in found: CollectResult, exactly: Bool = false) -> Ref? {
  best(text, in: found.snippets, exactly: exactly) { [$0.text] }.map {
    Ref(element: $0.element, frame: $0.frame, role: kAXStaticTextRole, name: "\"\($0.text)\"")
  }
}

let fieldRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXIncrementorRole, kAXSliderRole]
let dropdownRoles: Set<String> = [kAXPopUpButtonRole, kAXMenuButtonRole, kAXComboBoxRole]

/// The field or dropdown an action means: by its ref, or by its name once it's on screen.
func field(_ action: [String: Any], of roles: Set<String>) throws -> Ref {
  guard let name = action["name"] as? String else { return try live(action["ref"]) }
  var target: Ref?
  waitUntil(seconds: waitLimit(action, default: 3)) {
    guard let now = frontWindowNow() else { return false }
    let fields = CollectResult(elements: now.elements.filter { roles.contains($0.0.role) }, text: [])
    target = best(name, in: fields.elements) { _, item in ["label", "placeholder"].compactMap { item[$0] as? String } }?.0
      ?? words(saying: name, in: now).flatMap { nearest(to: $0.frame, in: fields.elements.map(\.0)) }
    return target != nil || Pulse.current?.still(for: 1.2) == true
  }
  guard let target else { throw fail("Nothing called \"\(name)\" to fill in showed up in the front window.") }
  return target
}

/// The field a label belongs to: the next one along on its line, else the first one under it.
func nearest(to label: CGRect, in fields: [Ref]) -> Ref? {
  let along = fields.filter { $0.frame.minY < label.maxY && $0.frame.maxY > label.minY && $0.frame.minX >= label.midX }
  if let next = along.min(by: { $0.frame.minX < $1.frame.minX }) { return next }
  let under = fields.filter { $0.frame.minY >= label.midY && $0.frame.minX < label.maxX && $0.frame.maxX > label.minX }
  return under.min { $0.frame.minY < $1.frame.minY }
}

/// Where the front window says `text` now: a control, or failing that, the words themselves. Words, or something that
/// only mentions them, will do once the control that says them has had `waited` long enough to show up.
private func sighting(of text: String, in now: CollectResult?, waited: TimeInterval, menuBar: Bool) -> (target: Ref?, drawn: CGRect?) {
  var target = now.flatMap { control(saying: text, in: $0, exactly: true) } ?? (menuBar ? menuBarItem(saying: text) : nil)
  if target == nil, waited > 0.3 { target = now.flatMap { words(saying: text, in: $0, exactly: true) } }
  if target == nil, waited > 0.6 { target = now.flatMap { control(saying: text, in: $0) ?? words(saying: text, in: $0) } }
  return (target, target == nil && (drawsItself(now) || waited > 0.6) ? pictured(text) : nil)
}

/// Clicks whatever says `text` once it's on screen: a control, a menu, or failing those, the words themselves.
func clickText(_ action: [String: Any], hud: Bool) throws -> String {
  let text = action["text"] as? String ?? ""
  var target: Ref?
  var drawn: CGRect?
  let started = Date()
  waitUntil(seconds: waitLimit(action, default: 3)) {
    (target, drawn) = sighting(of: text, in: frontWindowNow(), waited: Date().timeIntervalSince(started), menuBar: true)
    return target != nil || drawn != nil || Pulse.current?.still(for: 1.2) == true
  }
  guard let frame = target?.frame ?? drawn else { throw fail("Nothing saying \"\(text)\" showed up in the front window.") }
  let spot = CGPoint(x: frame.midX, y: frame.midY)
  if hud {
    let bounds = displayBoundsFor(spot)
    DispatchQueue.main.async { _ = hudHighlightOnMain(target: .rect(frame), on: bounds, label: nil, durationMs: 900) }
  }
  let button = (action["button"] as? String) ?? "left", count = (action["count"] as? Int) ?? 1
  if let target { try clickRef(target, button: button, count: count, flags: heldKeys(action)) } else {
    try click(spot, button: button, count: count, flags: heldKeys(action))
  }
  return "clicked"
}

/// A drag with the things it names found on screen, each given as its spot. A name is found when the drag runs, so
/// it can pick up or drop onto something that wasn't there when the engine looked. In place of that look, the screen
/// has to have gone still first. The engine does this without being told it can; telling it saved no looks.
func located(_ action: [String: Any]) throws -> [String: Any] {
  let points = action["points"] as? [[String: Any]] ?? []
  let names = points.compactMap { $0["name"] as? String }
  guard !names.isEmpty else { return action }
  if let front = frontApp(), offLimits(front) { throw fail(offLimitsMessage) }
  _ = Pulse.current?.settle()
  var frames: [CGRect?] = [], before: [CGRect?] = []
  let started = Date()
  waitUntil(seconds: 3) {
    let now = frontWindowNow(), waited = Date().timeIntervalSince(started)
    before = frames
    frames = names.map { name in
      let seen = sighting(of: name, in: now, waited: waited, menuBar: false)
      return seen.target?.frame ?? seen.drawn
    }
    // Things slide into place, like a renamed folder to its new spot in a list, so each has to be where it was last time.
    return (!frames.contains(nil) && frames == before) || (waited > 1.2 && Pulse.current?.still(for: 1.2) == true)
  }
  var found = frames.makeIterator()
  var action = action
  action["points"] = try points.map { point -> [String: Any] in
    guard let name = point["name"] as? String else { return point }
    guard let frame = found.next() ?? nil else { throw fail("Nothing saying \"\(name)\" showed up in the front window.") }
    return ["x": Double(frame.midX), "y": Double(frame.midY), "space": "screen"]
  }
  return action
}

/// Waits until an app is in front, or some text shows in the front window.
func waitFor(_ action: [String: Any]) throws -> String {
  let limit = min((action["seconds"] as? NSNumber)?.doubleValue ?? 5, 600)
  if let name = action["app"] as? String {
    let ready = waitUntil(seconds: limit) {
      guard let app = runningApp(name) else { return false }
      return frontmost()?.processIdentifier == app.processIdentifier && mainWindow(of: app.processIdentifier) != nil
    }
    guard ready else { throw fail("\(name) didn't come to the front.") }
    return "ready"
  }
  let text = action["text"] as? String ?? ""
  guard !plain(text).isEmpty else { throw fail("wait_for needs text or app.") }
  var stuck = false
  var read = Date()
  let ready = waitUntil(seconds: limit) {
    if isTakeoverTripped() { return true }
    let now = frontWindowNow()
    if let now, control(saying: text, in: now) != nil || now.text.contains(where: { mentions($0, text) }) { return true }
    if Date().timeIntervalSince(read) > (drawsItself(now) ? 0.3 : 0.8) {
      if pictured(text) != nil { return true }
      read = Date()
    }
    // It may say something else when it's done, or have gone wrong, so a still screen is worth another look.
    stuck = Pulse.current?.still(for: 4) == true
    return stuck
  }
  guard ready, !stuck else {
    throw fail("\"\(text)\" didn't show up\(stuck ? ", and the screen has been still for 4s: check whether it's done, or wait again" : "").")
  }
  return "ready"
}
