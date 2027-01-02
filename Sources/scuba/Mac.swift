// Scuba's eyes and hands on the Mac: reads the screen (a picture plus the front window's controls, each with a ref
// like e12), clicks, types and presses keys, and watches for the hotkey (Control+Space) and for you taking over
// (Escape twice, typing, or moving the mouse while it acts). Started life as Parley's Jarvis helper.
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Output

/// Events from the Mac (hotkey, takeover). The app sets this.
var onMacEvent: (([String: Any]) -> Void)?

func emit(_ object: [String: Any]) {
  onMacEvent?(object)
}

struct Failure: Error { let message: String }
func fail(_ message: String) -> Failure { Failure(message: message) }

func round1(_ value: CGFloat) -> Double { (Double(value) * 10).rounded() / 10 }
func rectJSON(_ rect: CGRect) -> [String: Any] {
  ["x": round1(rect.origin.x), "y": round1(rect.origin.y), "w": round1(rect.width), "h": round1(rect.height)]
}
func ms(since start: DispatchTime) -> Int { Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000) }

// MARK: - Main-thread helpers

func onMain<T>(_ work: () -> T) -> T {
  if Thread.isMainThread { return work() }
  return DispatchQueue.main.sync(execute: work)
}

// MARK: - Displays (global coordinates, top-left origin, in points: the same space CGEvent and AX use)

struct Display {
  let id: CGDirectDisplayID
  let index: Int  // 1 = the main display
  let bounds: CGRect
  let visible: CGRect
}

func displays() -> [Display] {
  var count: UInt32 = 0
  CGGetActiveDisplayList(0, nil, &count)
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
  CGGetActiveDisplayList(count, &ids, &count)
  let main = CGMainDisplayID()
  let ordered = ids.sorted { a, b in
    if a == main { return true }
    if b == main { return false }
    return CGDisplayBounds(a).minX < CGDisplayBounds(b).minX
  }
  let primaryHeight = CGDisplayBounds(main).height
  let visibleByID: [CGDirectDisplayID: CGRect] = onMain {
    var out: [CGDirectDisplayID: CGRect] = [:]
    for screen in NSScreen.screens {
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
      let frame = screen.visibleFrame
      out[CGDirectDisplayID(number.uint32Value)] = CGRect(
        x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }
    return out
  }
  return ordered.enumerated().map { offset, id in
    let bounds = CGDisplayBounds(id)
    return Display(id: id, index: offset + 1, bounds: bounds, visible: visibleByID[id] ?? bounds)
  }
}

func display(containing point: CGPoint, in list: [Display]) -> Display? {
  list.first { $0.bounds.contains(point) }
}

func displayJSON(_ d: Display) -> [String: Any] {
  ["index": d.index, "bounds": rectJSON(d.bounds), "visible": rectJSON(d.visible), "main": d.id == CGMainDisplayID()]
}

// MARK: - Apps

func regularApps() -> [NSRunningApplication] {
  NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
}

/// The names of the apps on this Mac, open or not.
func installedApps() -> [String] { Set(installedAppURLs().map { $0.deletingPathExtension().lastPathComponent }).sorted() }

/// Everything in this Mac's Applications folders and one folder further in.
func installedAppURLs() -> [URL] {
  let files = FileManager.default
  func inside(_ folder: URL) -> [URL] {
    (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
  }
  func isApp(_ url: URL) -> Bool { url.pathExtension == "app" }
  let found = files.urls(for: .allApplicationsDirectory, in: .allDomainsMask).flatMap(inside)
  return found.filter(isApp) + found.filter { !isApp($0) }.flatMap(inside).filter(isApp)
}

/// A running app by bundle id or name: exact first, then a name that starts with or contains the words.
func runningApp(_ query: String) -> NSRunningApplication? {
  let q = query.trimmingCharacters(in: .whitespaces).lowercased()
  guard !q.isEmpty else { return nil }
  let apps = regularApps()
  if let app = apps.first(where: { $0.bundleIdentifier?.lowercased() == q }) { return app }
  let stripped = q.hasSuffix(".app") ? String(q.dropLast(4)) : q
  if let app = apps.first(where: { $0.localizedName?.lowercased() == stripped }) { return app }
  if let app = apps.first(where: { $0.localizedName?.lowercased().hasPrefix(stripped) == true }) { return app }
  return apps.first(where: { $0.localizedName?.lowercased().contains(stripped) == true })
}

func appJSON(_ app: NSRunningApplication) -> [String: Any] {
  ["name": app.localizedName ?? "", "bundleId": app.bundleIdentifier ?? "", "pid": Int(app.processIdentifier)]
}

func frontApp() -> NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

/// The app in front, unless the job's rules keep Scuba out of it.
func frontmost() -> NSRunningApplication? { frontApp().flatMap { offLimits($0) ? nil : $0 } }

/// Check immediately and stop waiting as soon as the next operation is safe.
@discardableResult
func waitUntil(seconds: TimeInterval, ready: () -> Bool) -> Bool {
  let deadline = ProcessInfo.processInfo.systemUptime + seconds
  repeat {
    if Task.isCancelled || isTakeoverTripped() { return false }
    if ready() { return true }
    let remaining = deadline - ProcessInfo.processInfo.systemUptime
    if remaining <= 0 { return false }
    Thread.sleep(forTimeInterval: min(0.008, remaining))
  } while true
}

/// Brings an app to the front. AX's "frontmost" works from a background helper where `activate` alone may be refused.
func bringForward(_ app: NSRunningApplication) {
  if app.isHidden { app.unhide() }
  app.activate(options: [.activateAllWindows])
  AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
  if waitUntil(seconds: 0.6, ready: { frontmost()?.processIdentifier == app.processIdentifier }) { return }
  guard !isTakeoverTripped(), !Task.isCancelled else { return }
  if let url = app.bundleURL { _ = try? openThing(url.path) }
}

// MARK: - Accessibility

func ax(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func axString(_ value: CFTypeRef?) -> String? {
  guard let value else { return nil }
  if let s = value as? String { return s.isEmpty ? nil : s }
  if let n = value as? NSNumber { return n.stringValue }
  return nil
}

/// Strict string extraction for visible text (ignores numeric values like AXHeading levels or booleans).
func axText(_ value: CFTypeRef?) -> String? {
  guard let s = value as? String, !s.isEmpty else { return nil }
  return s
}

func axPoint(_ value: CFTypeRef?) -> CGPoint? {
  guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
  var point = CGPoint.zero
  return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
}

func axSize(_ value: CFTypeRef?) -> CGSize? {
  guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
  var size = CGSize.zero
  return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
}

func axFrame(_ element: AXUIElement) -> CGRect? {
  guard let origin = axPoint(ax(element, kAXPositionAttribute)), let size = axSize(ax(element, kAXSizeAttribute)) else { return nil }
  return CGRect(origin: origin, size: size)
}

func setFrame(_ window: AXUIElement, _ rect: CGRect) {
  var origin = rect.origin
  var size = rect.size
  if let p = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p) }
  if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s) }
  // A window moved to a smaller display is shrunk first, then placed again where it belongs.
  if let p = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p) }
}

func mainWindow(of pid: pid_t) -> AXUIElement? {
  let app = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(app, 0.4)
  if let w = ax(app, kAXFocusedWindowAttribute) { return (w as! AXUIElement) }
  if let w = ax(app, kAXMainWindowAttribute) { return (w as! AXUIElement) }
  if let list = ax(app, kAXWindowsAttribute) as? [AXUIElement] { return list.first }
  return nil
}

/// Finds the specific AX window of `pid` sitting on `target` display, matching `targetBounds`/`targetTitle` when known.
func windowOnDisplay(
  of pid: pid_t,
  matching targetBounds: CGRect?,
  title targetTitle: String?,
  on target: Display,
  in displayList: [Display]
) -> AXUIElement? {
  let app = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(app, 0.4)
  if let windows = ax(app, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty {
    var boundsMatch: AXUIElement?
    var bestOnDisplay: (AXUIElement, CGFloat)?
    for w in windows {
      guard let f = axFrame(w), f.width > 40, f.height > 40 else { continue }
      if let b = targetBounds,
        abs(f.minX - b.minX) < 16, abs(f.minY - b.minY) < 16,
        abs(f.width - b.width) < 16, abs(f.height - b.height) < 16
      {
        if targetTitle == nil || axString(ax(w, kAXTitleAttribute)) == targetTitle { return w }
        if boundsMatch == nil { boundsMatch = w }
      }
      if display(containing: CGPoint(x: f.midX, y: f.midY), in: displayList)?.id == target.id {
        let overlap: CGFloat
        if let b = targetBounds {
          let inter = f.intersection(b)
          overlap = inter.isNull ? 0 : inter.width * inter.height
        } else {
          overlap = f.width * f.height
        }
        if bestOnDisplay == nil || overlap > bestOnDisplay!.1 {
          bestOnDisplay = (w, overlap)
        }
      }
    }
    if let boundsMatch { return boundsMatch }
    if let best = bestOnDisplay?.0 { return best }
  }
  return mainWindow(of: pid)
}

/// Chromium and Electron apps build their accessibility tree only when asked. Their bundles carry a framework with
/// its own Helpers folder, which is how they're told apart from native apps.
let stateLock = NSLock()
var chromiumByPID: [pid_t: Bool] = [:]
var awakenedPIDs = Set<pid_t>()

func isChromium(_ app: NSRunningApplication) -> Bool {
  let pid = app.processIdentifier
  stateLock.lock()
  let known = chromiumByPID[pid]
  stateLock.unlock()
  if let known { return known }
  var found = false
  if let frameworks = app.bundleURL?.appendingPathComponent("Contents/Frameworks"),
    let items = try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)
  {
    for item in items where item.hasSuffix(" Framework.framework") {
      let helpers = frameworks.appendingPathComponent(item).appendingPathComponent("Helpers").path
      let versioned = frameworks.appendingPathComponent(item).appendingPathComponent("Versions/Current/Helpers").path
      if FileManager.default.fileExists(atPath: helpers) || FileManager.default.fileExists(atPath: versioned) {
        found = true
        break
      }
    }
  }
  stateLock.lock()
  chromiumByPID[pid] = found
  stateLock.unlock()
  return found
}

/// Turns on the full tree in Electron and Chromium apps. Returns true the first time, when the tree is still building.
func wakeAccessibility(_ app: NSRunningApplication) -> Bool {
  let element = AXUIElementCreateApplication(app.processIdentifier)
  AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
  guard isChromium(app) else { return false }
  AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
  stateLock.lock()
  let inserted = awakenedPIDs.insert(app.processIdentifier).inserted
  stateLock.unlock()
  return inserted
}

/// Moving a window while AXEnhancedUserInterface is on animates badly, so it's off for the move.
func withPlainUI<T>(_ pid: pid_t, _ work: () -> T) -> T {
  stateLock.lock()
  let wasAwakened = awakenedPIDs.contains(pid)
  stateLock.unlock()
  guard wasAwakened else { return work() }
  let element = AXUIElementCreateApplication(pid)
  AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
  defer { AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
  return work()
}

// Apple's own role names for things a person clicks, types into or picks.
let actionableRoles: Set<String> = [
  kAXButtonRole, "AXLink", kAXTextFieldRole, kAXTextAreaRole, kAXCheckBoxRole, kAXRadioButtonRole,
  kAXPopUpButtonRole, kAXComboBoxRole, kAXMenuItemRole, kAXMenuButtonRole, kAXSliderRole,
  kAXDisclosureTriangleRole, kAXIncrementorRole, kAXColorWellRole, kAXRowRole, kAXCellRole, "AXTab",
]

// Roles that carry visible screen/table text.
let readableTextRoles: Set<String> = [
  kAXStaticTextRole, "AXHeading", kAXCellRole, kAXRowRole, kAXTextAreaRole, kAXTextFieldRole,
]

struct TextSnippet {
  let element: AXUIElement
  let text: String
  let frame: CGRect
  let y: CGFloat
  let order: Int
}

struct CollectResult {
  let elements: [(Ref, [String: Any])]
  let text: [String]
  /// The same text piece by piece, each with where it is.
  var snippets: [TextSnippet] = []
}

struct Ref {
  let element: AXUIElement
  let frame: CGRect
  let role: String
  /// What it says, for telling you and the engine about it.
  let name: String

  /// Whether `other` is this control as its app has since rebuilt it: the same kind of thing, saying the same, in the same place.
  func isSame(as other: Ref) -> Bool {
    role == other.role && name == other.name && abs(frame.midX - other.frame.midX) <= 2 && abs(frame.midY - other.frame.midY) <= 2
      && abs(frame.width - other.frame.width) <= 2 && abs(frame.height - other.frame.height) <= 2
  }
}

var refs: [Int: Ref] = [:]

func setRefs(_ next: [Int: Ref]) {
  stateLock.lock()
  refs = next
  stateLock.unlock()
}

func getRef(_ number: Int) -> Ref? {
  stateLock.lock()
  let ref = refs[number]
  stateLock.unlock()
  return ref
}

let elementAttributes = [
  kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
  kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
  kAXPlaceholderValueAttribute,
] as CFArray

func clip(_ text: String?, _ limit: Int) -> String? {
  guard let text else { return nil }
  let single = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
  if single.isEmpty { return nil }
  return single.count > limit ? String(single.prefix(limit)) + "…" : single
}

func cleanTextSnippet(_ raw: String, maxLength: Int = 400) -> String? {
  let collapsed = raw
    .replacingOccurrences(of: "\r\n", with: " ")
    .replacingOccurrences(of: "\n", with: " ")
    .replacingOccurrences(of: "\r", with: " ")
    .replacingOccurrences(of: "\t", with: " ")
    .trimmingCharacters(in: .whitespacesAndNewlines)
  if collapsed.isEmpty { return nil }
  return collapsed.count > maxLength ? String(collapsed.prefix(maxLength)) + "…" : collapsed
}

/// Groups visible text snippets into horizontal rows (within 8 pt Y), sorted left-to-right and joined with " | ".
func formatVisibleText(_ snippets: [TextSnippet], maxLines: Int, maxChars: Int) -> [String] {
  guard !snippets.isEmpty, maxLines > 0, maxChars > 0 else { return [] }
  let sorted = snippets.sorted { a, b in
    if a.y != b.y { return a.y < b.y }
    if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
    return a.order < b.order
  }

  var rows: [[TextSnippet]] = []
  var rowAnchorY: CGFloat = 0
  for snippet in sorted {
    if rows.isEmpty || (snippet.y - rowAnchorY) > 8.0 {
      rows.append([snippet])
      rowAnchorY = snippet.y
    } else {
      rows[rows.count - 1].append(snippet)
    }
  }

  var lines: [String] = []
  var totalChars = 0
  for row in rows {
    let ordered = row.sorted { a, b in
      if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
      return a.order < b.order
    }
    var kept: [TextSnippet] = []
    for item in ordered {
      // Suppress parent/child duplicates (e.g. AXHeading/AXCell + child AXStaticText at the same spot)
      // while preserving distinct table columns that happen to hold the same string.
      if kept.contains(where: { $0.text == item.text && $0.frame.intersects(item.frame) }) { continue }
      kept.append(item)
    }
    if kept.isEmpty { continue }
    let line = kept.map(\.text).joined(separator: " | ")
    if line == lines.last { continue }
    if lines.count >= maxLines { break }
    let needed = line.count + (lines.isEmpty ? 0 : 1)
    if totalChars + needed > maxChars {
      let remaining = maxChars - totalChars - (lines.isEmpty ? 0 : 1)
      if remaining >= 24 {
        lines.append(String(line.prefix(remaining - 1)) + "…")
      }
      break
    }
    lines.append(line)
    totalChars += needed
  }
  return lines
}

/// Walks a window's tree and keeps what can be acted on (up to `limit`) and optionally visible screen/table text,
/// all in one pass with zero extra AX IPC calls.
func collect(
  window: AXUIElement,
  limit: Int,
  budget: Double,
  collectText: Bool = false,
  maxTextLines: Int = 180,
  maxTextChars: Int = 8000
) -> CollectResult {
  let start = Date()
  let windowFrame = axFrame(window) ?? .infinite
  var found: [(Ref, [String: Any])] = []
  var snippets: [TextSnippet] = []
  var snippetOrder = 0
  var visited = 0
  var stack: [(AXUIElement, Int, Bool, Bool)] = [(window, 0, false, false)]
  while let (element, depth, inWebParent, inTarget) = stack.popLast() {
    visited += 1
    if visited > 8000 || Date().timeIntervalSince(start) > budget { break }
    var raw: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(element, elementAttributes, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
      let values = raw as? [AnyObject], values.count == 11
    else { continue }
    func value(_ index: Int) -> CFTypeRef? {
      let v = values[index] as CFTypeRef
      if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
      return v
    }
    let role = axString(value(0)) ?? ""
    let inWeb = inWebParent || role == "AXWebArea"
    var frame: CGRect?
    if let origin = axPoint(value(5)), let size = axSize(value(6)) { frame = CGRect(origin: origin, size: size) }
    // Something wholly outside the window is scrolled away; its children are too.
    if let frame, frame.width > 0, frame.height > 0, !windowFrame.isInfinite, !frame.intersects(windowFrame), depth > 0 { continue }
    var isTarget = inTarget
    // A picture with a name is a target of its own (a file's icon, a photo) unless it's part of one, like a button's
    // icon, or too small to be more than decoration.
    let isPicture = role == kAXImageRole && !inTarget && min(frame?.width ?? 0, frame?.height ?? 0) >= 20 && clip(axString(value(2)) ?? axString(value(3)), 1) != nil
    if actionableRoles.contains(role) || isPicture, let frame, frame.width >= 2, frame.height >= 2 {
      let enabled = (value(8) as? Bool) ?? true
      let title = clip(axString(value(2)), 80)
      let description = clip(axString(value(3)), 80)
      let text = clip(axString(value(4)), 80)
      let placeholder = clip(axString(value(10)), 60)
      // Rows and cells with nothing to say are layout, not targets.
      let quiet = (role == kAXRowRole || role == kAXCellRole) && title == nil && description == nil && text == nil
      if enabled && !quiet {
        isTarget = true
        var item: [String: Any] = ["role": role]
        if let s = axString(value(1)) { item["subrole"] = s }
        if let label = title ?? description { item["label"] = label }
        if let text, text != (title ?? description) { item["value"] = text }
        if let placeholder { item["placeholder"] = placeholder }
        if (value(9) as? Bool) == true { item["focused"] = true }
        if inWeb { item["web"] = true }
        let name = title ?? description ?? placeholder ?? text
        found.append((Ref(element: element, frame: frame, role: role, name: name.map { "\"\($0)\"" } ?? "That control"), item))
      }
    }
    if collectText, readableTextRoles.contains(role), let frame, frame.width >= 2, frame.height >= 4,
      windowFrame.isInfinite || frame.intersects(windowFrame)
    {
      let rawText: String?
      switch role {
      case kAXStaticTextRole:
        rawText = axText(value(4)) ?? axText(value(2)) ?? axText(value(3))
      case "AXHeading":
        // AXValue on AXHeading is the heading level integer (1..6), so read title/description only.
        rawText = axText(value(2)) ?? axText(value(3))
      case kAXCellRole:
        rawText = axText(value(4)) ?? axText(value(2)) ?? axText(value(3))
      case kAXRowRole:
        rawText = axText(value(4)) ?? axText(value(2))
      case kAXTextAreaRole, kAXTextFieldRole:
        rawText = axText(value(4))
      default:
        rawText = nil
      }
      if let rawText {
        if role == kAXTextAreaRole, rawText.contains("\n") {
          for (idx, sub) in rawText.split(whereSeparator: \.isNewline).prefix(maxTextLines).enumerated() {
            if let cleaned = cleanTextSnippet(String(sub)) {
              snippets.append(TextSnippet(element: element, text: cleaned, frame: frame, y: frame.minY + CGFloat(idx) * 10, order: snippetOrder))
              snippetOrder += 1
            }
          }
        } else if let cleaned = cleanTextSnippet(rawText) {
          snippets.append(TextSnippet(element: element, text: cleaned, frame: frame, y: frame.minY, order: snippetOrder))
          snippetOrder += 1
        }
      }
    }
    if depth < 60, let children = value(7) as? [AXUIElement] {
      for child in children.reversed() { stack.append((child, depth + 1, inWeb, isTarget)) }
    }
  }
  found.sort { a, b in
    let ay = (a.0.frame.minY / 8).rounded(), by = (b.0.frame.minY / 8).rounded()
    return ay == by ? a.0.frame.minX < b.0.frame.minX : ay < by
  }
  let visibleLines = collectText ? formatVisibleText(snippets, maxLines: maxTextLines, maxChars: maxTextChars) : []
  return CollectResult(elements: Array(found.prefix(limit)), text: visibleLines, snippets: snippets)
}

// MARK: - Window list

func windowList(exclude: Set<CGWindowID>, displayList: [Display]) -> [[String: Any]] {
  guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
  let front = frontmost()?.processIdentifier
  var seenFront = false
  var out: [[String: Any]] = []
  for window in info {
    guard (window[kCGWindowLayer as String] as? Int) == 0,
      let number = window[kCGWindowNumber as String] as? Int, !exclude.contains(CGWindowID(number)),
      let pid = window[kCGWindowOwnerPID as String] as? Int,
      let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
      bounds.width > 40, bounds.height > 40
    else { continue }
    if let alpha = window[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
    if offLimits(pid_t(pid), name: window[kCGWindowOwnerName as String] as? String) { continue }
    let app = NSRunningApplication(processIdentifier: pid_t(pid))
    var item: [String: Any] = [
      "id": number, "app": window[kCGWindowOwnerName as String] as? String ?? app?.localizedName ?? "",
      "bundleId": app?.bundleIdentifier ?? "", "pid": pid, "bounds": rectJSON(bounds),
    ]
    if let title = window[kCGWindowName as String] as? String, !title.isEmpty { item["title"] = title }
    if let d = display(containing: CGPoint(x: bounds.midX, y: bounds.midY), in: displayList) { item["display"] = d.index }
    if pid_t(pid) == front && !seenFront {
      item["focused"] = true
      seenFront = true
    }
    out.append(item)
  }
  return out
}

struct WindowMatch {
  let pid: pid_t
  let bounds: CGRect
  let title: String?
}

/// Topmost visible normal window sitting on `target` display in on-screen Z-order (same rules as `windowList`).
func topmostWindow(on target: Display, in displayList: [Display], exclude: Set<CGWindowID>) -> WindowMatch? {
  guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
  var fallback: WindowMatch?
  for window in info {
    guard (window[kCGWindowLayer as String] as? Int) == 0,
      let number = window[kCGWindowNumber as String] as? Int, !exclude.contains(CGWindowID(number)),
      let pid = window[kCGWindowOwnerPID as String] as? Int,
      let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
      bounds.width > 40, bounds.height > 40
    else { continue }
    if let alpha = window[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
    guard display(containing: CGPoint(x: bounds.midX, y: bounds.midY), in: displayList)?.id == target.id else { continue }
    let title = (window[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let match = WindowMatch(pid: pid_t(pid), bounds: bounds, title: title)
    if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
      if app.activationPolicy == .regular { return match }
      if fallback == nil { fallback = match }
    }
  }
  return fallback
}

/// The middle of the front app's front window. Asks the window server, so a busy app can't hold it up.
func frontWindowCentre() -> CGPoint? {
  guard let pid = frontApp()?.processIdentifier,
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
  else { return nil }
  for window in info where window[kCGWindowOwnerPID as String] as? Int == Int(pid) && window[kCGWindowLayer as String] as? Int == 0 {
    guard let raw = window[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary),
      bounds.width > 40, bounds.height > 40 else { continue }
    return CGPoint(x: bounds.midX, y: bounds.midY)
  }
  return nil
}

func listWindows(_ args: [String: Any]) -> [String: Any] {
  let exclude = Set((args["excludeWindowIds"] as? [Int] ?? []).map { CGWindowID($0) })
  let list = displays()
  var out: [String: Any] = ["displays": list.map(displayJSON), "windows": windowList(exclude: exclude, displayList: list)]
  if let app = frontmost() {
    var front = appJSON(app)
    if let window = mainWindow(of: app.processIdentifier), let title = axString(ax(window, kAXTitleAttribute)) { front["window"] = title }
    out["frontApp"] = front
  }
  return out
}

// MARK: - Screen capture (ScreenCaptureKit, in memory)

var cachedContent: (Any, Date)?

@available(macOS 14.0, *)
func shareableContent(fresh: Bool) throws -> SCShareableContent {
  if !fresh {
    stateLock.lock()
    let cached = cachedContent
    stateLock.unlock()
    if let (content, at) = cached, Date().timeIntervalSince(at) < 5, let c = content as? SCShareableContent { return c }
  }
  let done = DispatchSemaphore(value: 0)
  var result: SCShareableContent?
  var problem: Error?
  SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
    result = content
    problem = error
    done.signal()
  }
  if done.wait(timeout: .now() + 3) == .timedOut { throw fail("The screen didn't answer in time.") }
  guard let result else { throw fail(problem.map { "Screen recording isn't allowed: \($0.localizedDescription)" } ?? "Screen recording isn't allowed.") }
  stateLock.lock()
  cachedContent = (result, Date())
  stateLock.unlock()
  return result
}

struct Capture {
  let jpeg: Data
  let width: Int
  let height: Int
}

func capture(_ target: Display, maxSide: Int, quality: Double, exclude: Set<CGWindowID>) throws -> Capture {
  guard #available(macOS 14.0, *) else { throw fail("Reading the screen needs macOS 14 or later.") }
  let hud = currentHudState()
  let exclude = exclude.union(hiddenWindows())
  var allExclude = exclude
  if hud.id != 0 { allExclude.insert(hud.id) }
  var mustFind = exclude
  if hud.id != 0 && hud.visible { mustFind.insert(hud.id) }
  var content = try shareableContent(fresh: false)
  if !mustFind.isEmpty, !mustFind.allSatisfy({ id in content.windows.contains { $0.windowID == id } }) {
    content = try shareableContent(fresh: true)
  }
  guard let scDisplay = content.displays.first(where: { $0.displayID == target.id }) else { throw fail("That display isn't available.") }
  let filter = SCContentFilter(display: scDisplay, excludingWindows: content.windows.filter { allExclude.contains($0.windowID) })
  // macOS takes no picture at all once every window is left out.
  let empty = !content.windows.contains { !allExclude.contains($0.windowID) && $0.frame.intersects(target.bounds) }
  let scale = min(1, CGFloat(maxSide) / max(target.bounds.width, target.bounds.height))
  let width = Int((target.bounds.width * scale).rounded())
  let height = Int((target.bounds.height * scale).rounded())
  if empty { return try blankCapture(width: width, height: height) }
  let configuration = SCStreamConfiguration()
  configuration.width = width
  configuration.height = height
  configuration.showsCursor = true
  configuration.pixelFormat = kCVPixelFormatType_32BGRA
  configuration.colorSpaceName = CGColorSpace.sRGB
  let done = DispatchSemaphore(value: 0)
  var image: CGImage?
  var problem: Error?
  SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { picture, error in
    image = picture
    problem = error
    done.signal()
  }
  if done.wait(timeout: .now() + 3) == .timedOut { throw fail("The screen capture timed out.") }
  guard let image else { throw fail(problem?.localizedDescription ?? "The screen couldn't be captured.") }
  return Capture(jpeg: try encoded(image, as: .jpeg, quality: quality), width: image.width, height: image.height)
}

private func blankCapture(width: Int, height: Int) throws -> Capture {
  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
  guard let image = context?.makeImage() else { throw fail("Couldn't encode the picture.") }
  return Capture(jpeg: try encoded(image, as: .jpeg), width: width, height: height)
}

/// Where the last picture was taken, so a click given in the picture's pixels lands on the right screen point.
var lastShot: (display: CGRect, width: Int, height: Int)?

func currentLastShot() -> (display: CGRect, width: Int, height: Int)? {
  stateLock.lock()
  let shot = lastShot
  stateLock.unlock()
  return shot
}

func setLastShot(_ shot: (display: CGRect, width: Int, height: Int)) {
  stateLock.lock()
  lastShot = shot
  stateLock.unlock()
}

func toScreen(_ x: Double, _ y: Double) throws -> CGPoint {
  guard let shot = currentLastShot() else { throw fail("Read the screen first, so clicks can be placed.") }
  return CGPoint(
    x: shot.display.minX + CGFloat(x) * shot.display.width / CGFloat(shot.width),
    y: shot.display.minY + CGFloat(y) * shot.display.height / CGFloat(shot.height))
}

func toNormalizedScreen(_ x: Double, _ y: Double) -> CGPoint {
  let bounds = currentLastShot()?.display ?? CGDisplayBounds(CGMainDisplayID())
  let nx = min(max(x, 0), 1000) / 1000.0
  let ny = min(max(y, 0), 1000) / 1000.0
  return CGPoint(
    x: bounds.minX + CGFloat(nx) * bounds.width,
    y: bounds.minY + CGFloat(ny) * bounds.height)
}

func toImage(_ point: CGPoint) -> (Double, Double)? {
  guard let shot = currentLastShot(), shot.display.contains(point) else { return nil }
  return (
    round1((point.x - shot.display.minX) * CGFloat(shot.width) / shot.display.width),
    round1((point.y - shot.display.minY) * CGFloat(shot.height) / shot.display.height)
  )
}

func buildElements(_ collected: [(Ref, [String: Any])]) -> ([Int: Ref], [[String: Any]]) {
  var nextRefs: [Int: Ref] = [:]
  var elements: [[String: Any]] = []
  elements.reserveCapacity(collected.count)
  for (offset, entry) in collected.enumerated() {
    let number = offset + 1
    nextRefs[number] = entry.0
    var item = entry.1
    item["ref"] = "e\(number)"
    item["screen"] = rectJSON(entry.0.frame)
    let center = CGPoint(x: entry.0.frame.midX, y: entry.0.frame.midY)
    if let (x, y) = toImage(center) {
      item["x"] = x
      item["y"] = y
    }
    elements.append(item)
  }
  return (nextRefs, elements)
}

// MARK: - Transparent click-through HUD overlay

enum HUDTarget {
  case point(CGPoint)
  case rect(CGRect)
  case drag(CGPoint, CGPoint)
}

final class HUDView: NSView {
  var target: HUDTarget?
  var label: String?

  override var isFlipped: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.clear.setFill()
    dirtyRect.fill()
    guard let target, let ctx = NSGraphicsContext.current?.cgContext else { return }

    let cyan = NSColor(srgbRed: 0.36, green: 0.89, blue: 1.0, alpha: 0.94)
    let iceGlow = NSColor(srgbRed: 0.45, green: 0.92, blue: 1.0, alpha: 0.28)
    let coreGlow = NSColor(srgbRed: 0.74, green: 0.97, blue: 1.0, alpha: 0.98)

    func drawRing(at pt: CGPoint, radius: CGFloat = 18) {
      let ringRect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
      ctx.saveGState()
      ctx.setShadow(offset: .zero, blur: 10, color: cyan.withAlphaComponent(0.62).cgColor)
      let halo = NSBezierPath(ovalIn: ringRect.insetBy(dx: -3, dy: -3))
      halo.lineWidth = 4.5
      iceGlow.setStroke()
      halo.stroke()

      let ring = NSBezierPath(ovalIn: ringRect)
      ring.lineWidth = 2.2
      cyan.setStroke()
      ring.stroke()

      let dot = NSBezierPath(ovalIn: CGRect(x: pt.x - 2.5, y: pt.y - 2.5, width: 5, height: 5))
      coreGlow.setFill()
      dot.fill()
      ctx.restoreGState()
    }

    let anchorRect: CGRect
    switch target {
    case .point(let pt):
      drawRing(at: pt)
      anchorRect = CGRect(x: pt.x - 18, y: pt.y - 18, width: 36, height: 36)
    case .rect(let rect):
      let padded = rect.insetBy(dx: -4, dy: -4)
      let radius = min(10, max(4, min(padded.width, padded.height) * 0.25))
      ctx.saveGState()
      ctx.setShadow(offset: .zero, blur: 10, color: cyan.withAlphaComponent(0.55).cgColor)
      let fillPath = NSBezierPath(roundedRect: padded, xRadius: radius, yRadius: radius)
      cyan.withAlphaComponent(0.08).setFill()
      fillPath.fill()

      let glowPath = NSBezierPath(roundedRect: padded.insetBy(dx: -2, dy: -2), xRadius: radius + 2, yRadius: radius + 2)
      glowPath.lineWidth = 4.0
      iceGlow.setStroke()
      glowPath.stroke()

      let strokePath = NSBezierPath(roundedRect: padded, xRadius: radius, yRadius: radius)
      strokePath.lineWidth = 2.0
      cyan.setStroke()
      strokePath.stroke()
      ctx.restoreGState()
      anchorRect = padded
    case .drag(let from, let to):
      ctx.saveGState()
      ctx.setShadow(offset: .zero, blur: 6, color: cyan.withAlphaComponent(0.50).cgColor)
      let line = NSBezierPath()
      line.move(to: from)
      line.line(to: to)
      line.lineWidth = 2.0
      line.setLineDash([6, 4], count: 2, phase: 0)
      cyan.withAlphaComponent(0.76).setStroke()
      line.stroke()
      ctx.restoreGState()
      drawRing(at: from, radius: 13)
      drawRing(at: to, radius: 18)
      anchorRect = CGRect(x: to.x - 18, y: to.y - 18, width: 36, height: 36)
    }

    if let label, !label.isEmpty {
      let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.90, green: 0.98, blue: 1.0, alpha: 0.96),
      ]
      let text = NSAttributedString(string: label, attributes: attrs)
      let textSize = text.size()
      let padX: CGFloat = 8
      let padY: CGFloat = 3.5
      let pillW = ceil(textSize.width + padX * 2)
      let pillH = ceil(textSize.height + padY * 2)
      var pillX = anchorRect.midX - pillW / 2
      var pillY = anchorRect.minY - pillH - 8
      if pillY < 8 { pillY = anchorRect.maxY + 8 }
      pillX = min(max(8, pillX), max(8, bounds.width - pillW - 8))
      pillY = min(max(8, pillY), max(8, bounds.height - pillH - 8))
      let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
      let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
      NSColor(srgbRed: 0.05, green: 0.08, blue: 0.12, alpha: 0.84).setFill()
      pillPath.fill()
      cyan.withAlphaComponent(0.45).setStroke()
      pillPath.lineWidth = 1.0
      pillPath.stroke()
      text.draw(at: CGPoint(x: pillRect.minX + padX, y: pillRect.minY + padY))
    }
  }
}

var hudWindow: NSWindow?
var hudView: HUDView?
var hudDisplayBounds: CGRect = .zero
var hudWindowID: CGWindowID = 0
var hudVisible = false
var hudGeneration: UInt64 = 0
var hudFadeTimer: DispatchWorkItem?

func currentHudState() -> (id: CGWindowID, visible: Bool) {
  stateLock.lock()
  let result = (hudWindowID, hudVisible)
  stateLock.unlock()
  return result
}

func setHudState(id: CGWindowID, visible: Bool) {
  stateLock.lock()
  hudWindowID = id
  hudVisible = visible
  stateLock.unlock()
}

func cgRectToAppKit(_ rect: CGRect) -> NSRect {
  let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
  return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
}

func displayBoundsFor(_ point: CGPoint) -> CGRect {
  let list = displays()
  if let d = display(containing: point, in: list) { return d.bounds }
  if let shot = currentLastShot() { return shot.display }
  return list.first?.bounds ?? CGDisplayBounds(CGMainDisplayID())
}

func ensureHudWindowOnMain(for displayBounds: CGRect) -> (NSWindow, HUDView, CGWindowID) {
  let nsFrame = cgRectToAppKit(displayBounds)
  if let win = hudWindow, let view = hudView {
    if hudDisplayBounds != displayBounds {
      win.setFrame(nsFrame, display: false)
      view.frame = NSRect(origin: .zero, size: displayBounds.size)
      hudDisplayBounds = displayBounds
    }
    let wid = win.windowNumber > 0 ? CGWindowID(win.windowNumber) : 0
    return (win, view, wid)
  }
  let win = NSWindow(contentRect: nsFrame, styleMask: [.borderless], backing: .buffered, defer: false)
  win.ignoresMouseEvents = true
  win.isOpaque = false
  win.backgroundColor = .clear
  win.level = .floating
  win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
  win.hasShadow = false
  win.isReleasedWhenClosed = false
  let view = HUDView(frame: NSRect(origin: .zero, size: displayBounds.size))
  view.autoresizingMask = [.width, .height]
  win.contentView = view
  hudWindow = win
  hudView = view
  hudDisplayBounds = displayBounds
  let wid = win.windowNumber > 0 ? CGWindowID(win.windowNumber) : 0
  setHudState(id: wid, visible: false)
  return (win, view, wid)
}

func hudHighlightOnMain(target: HUDTarget, on displayBounds: CGRect, label: String?, durationMs: Int) -> CGWindowID {
  hudGeneration &+= 1
  let gen = hudGeneration
  hudFadeTimer?.cancel()
  hudFadeTimer = nil

  let (win, view, _) = ensureHudWindowOnMain(for: displayBounds)
  let localTarget: HUDTarget
  switch target {
  case .point(let pt):
    localTarget = .point(CGPoint(x: pt.x - displayBounds.minX, y: pt.y - displayBounds.minY))
  case .rect(let r):
    localTarget = .rect(CGRect(x: r.minX - displayBounds.minX, y: r.minY - displayBounds.minY, width: r.width, height: r.height))
  case .drag(let from, let to):
    localTarget = .drag(
      CGPoint(x: from.x - displayBounds.minX, y: from.y - displayBounds.minY),
      CGPoint(x: to.x - displayBounds.minX, y: to.y - displayBounds.minY)
    )
  }
  view.target = localTarget
  view.label = label
  view.needsDisplay = true
  win.alphaValue = 1.0
  win.orderFrontRegardless()
  let wid = win.windowNumber > 0 ? CGWindowID(win.windowNumber) : 0
  setHudState(id: wid, visible: true)

  if durationMs > 0 {
    let item = DispatchWorkItem {
      guard gen == hudGeneration else { return }
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = 0.22
        hudWindow?.animator().alphaValue = 0
      }, completionHandler: {
        guard gen == hudGeneration else { return }
        hudView?.target = nil
        hudView?.label = nil
        hudView?.needsDisplay = true
        hudWindow?.orderOut(nil)
        let currentID = hudWindow.map { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : 0 } ?? 0
        setHudState(id: currentID, visible: false)
      })
    }
    hudFadeTimer = item
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(durationMs), execute: item)
  }
  return wid
}

func hudClear() {
  onMain {
    hudGeneration &+= 1
    hudFadeTimer?.cancel()
    hudFadeTimer = nil
    hudView?.target = nil
    hudView?.label = nil
    hudView?.needsDisplay = true
    hudWindow?.alphaValue = 0
    hudWindow?.orderOut(nil)
    let wid = hudWindow.map { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : 0 } ?? 0
    setHudState(id: wid, visible: false)
  }
}

func hudHighlightCommand(_ args: [String: Any]) throws -> [String: Any] {
  let label = args["label"] as? String
  let durationMs = (args["durationMs"] as? NSNumber)?.intValue ?? 1100
  if args["ref"] != nil {
    let ref = try lookup(args["ref"])
    let center = CGPoint(x: ref.frame.midX, y: ref.frame.midY)
    let bounds = displayBoundsFor(center)
    let wid = onMain { hudHighlightOnMain(target: .rect(ref.frame), on: bounds, label: label, durationMs: durationMs) }
    return ["shown": true, "windowId": Int(wid), "rect": rectJSON(ref.frame)]
  }
  let pt = try point(args, "x", "y")
  let bounds = displayBoundsFor(pt)
  let wid = onMain { hudHighlightOnMain(target: .point(pt), on: bounds, label: label, durationMs: durationMs) }
  return ["shown": true, "windowId": Int(wid), "x": round1(pt.x), "y": round1(pt.y)]
}

// MARK: - Screen reading

func encodePixelBufferJPEG(_ pixelBuffer: CVPixelBuffer, quality: Double) -> Capture? {
  CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
  guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
  let width = CVPixelBufferGetWidth(pixelBuffer)
  let height = CVPixelBufferGetHeight(pixelBuffer)
  let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
  guard width > 0, height > 0 else { return nil }
  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
  let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
  guard let ctx = CGContext(
    data: base,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: bytesPerRow,
    space: colorSpace,
    bitmapInfo: bitmapInfo
  ), let image = ctx.makeImage() else { return nil }
  let data = NSMutableData()
  guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
  CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
  guard CGImageDestinationFinalize(destination) else { return nil }
  return Capture(jpeg: data as Data, width: image.width, height: image.height)
}

func readScreen(_ args: [String: Any], region: Region? = nil) throws -> [String: Any] {
  let started = DispatchTime.now()
  let exclude = Set((args["excludeWindowIds"] as? [Int] ?? []).map { CGWindowID($0) })
  let includeText = region == nil && ((args["includeText"] as? Bool) ?? true)
  let maxSide = (args["maxSide"] as? Int) ?? 1280
  let limit = min((args["maxElements"] as? Int) ?? 160, 400)
  let maxTextLines = min(max((args["maxTextLines"] as? Int) ?? 180, 1), 400)
  let list = displays()

  let explicitApp = (args["app"] as? String).flatMap { $0.isEmpty ? nil : $0 }
  let explicitDisplay = (args["display"] as? Int).flatMap { index in list.first { $0.index == index } }

  var targetApp: NSRunningApplication?
  var window: AXUIElement?
  var windowFrame: CGRect?
  var fresh = false
  var matchedWindow: WindowMatch?

  if let name = explicitApp {
    guard let app = runningApp(name) else { throw fail("\(name) isn't open.") }
    targetApp = app
    fresh = wakeAccessibility(app)
    if let explicitDisplay {
      window = windowOnDisplay(of: app.processIdentifier, matching: nil, title: nil, on: explicitDisplay, in: list)
    } else {
      window = mainWindow(of: app.processIdentifier)
    }
    if let window { windowFrame = axFrame(window) }
  } else if let explicitDisplay {
    let front = frontmost()
    let frontWin = front.flatMap { mainWindow(of: $0.processIdentifier) }
    let frontFrame = frontWin.flatMap(axFrame)
    let frontOnDisplay = frontFrame.flatMap { display(containing: CGPoint(x: $0.midX, y: $0.midY), in: list)?.id == explicitDisplay.id } ?? false
    if frontOnDisplay, let app = front {
      targetApp = app
      fresh = wakeAccessibility(app)
      window = frontWin
      windowFrame = frontFrame
    } else if let top = topmostWindow(on: explicitDisplay, in: list, exclude: exclude),
      let app = NSRunningApplication(processIdentifier: top.pid)
    {
      matchedWindow = top
      targetApp = app
      fresh = wakeAccessibility(app)
      window = windowOnDisplay(of: top.pid, matching: top.bounds, title: top.title, on: explicitDisplay, in: list)
      windowFrame = window.flatMap(axFrame) ?? top.bounds
    }
  } else {
    targetApp = frontmost()
    if let app = targetApp {
      fresh = wakeAccessibility(app)
      window = mainWindow(of: app.processIdentifier)
      if let window { windowFrame = axFrame(window) }
    }
  }

  var chosen = explicitDisplay ?? list.first
  if explicitDisplay == nil, let frame = windowFrame, let d = display(containing: CGPoint(x: frame.midX, y: frame.midY), in: list) {
    chosen = d
  }
  guard let target = chosen else { throw fail("No display found.") }

  // The picture is taken while the tree is walked.
  var shot: Capture?
  var shotProblem: String?
  var captureMs = 0
  let captured = DispatchGroup()
  let captureStart = DispatchTime.now()
  captured.enter()
  DispatchQueue.global(qos: .userInteractive).async {
    defer { captured.leave() }
    do {
      if let region {
        shot = try captureRegion(region, maxSide: maxSide, quality: 0.75, exclude: exclude)
      } else {
        shot = try capture(target, maxSide: maxSide, quality: (args["quality"] as? Double) ?? 0.72, exclude: exclude)
      }
    } catch {
      shotProblem = (error as? Failure)?.message ?? error.localizedDescription
    }
    captureMs = ms(since: captureStart)
  }

  let axStarted = DispatchTime.now()
  if fresh, let targetApp {
    waitUntil(seconds: 0.15) {
      guard let candidate = mainWindow(of: targetApp.processIdentifier),
            let children = ax(candidate, kAXChildrenAttribute) as? [AXUIElement] else { return false }
      return !children.isEmpty
    }
    if window == nil {
      let app = targetApp
      if let top = matchedWindow {
        window = windowOnDisplay(of: top.pid, matching: top.bounds, title: top.title, on: target, in: list)
      } else {
        window = mainWindow(of: app.processIdentifier)
      }
      if let window { windowFrame = axFrame(window) }
    }
  }
  let collected = collectWithMenus(window, limit: limit, budget: 0.35, text: includeText, maxTextLines: maxTextLines)
  let axMs = ms(since: axStarted)
  captured.wait()

  if let shot { setLastShot((region ?? target.bounds, shot.width, shot.height)) }

  // A selected screenshot must not be accompanied by text from outside it.
  let visible = region.map { area in
    collected.elements.filter { !$0.0.frame.isEmpty && area.contains($0.0.frame) }
  } ?? collected.elements
  let (nextRefs, elements) = buildElements(visible)
  setRefs(nextRefs)

  var out: [String: Any] = [
    "display": displayJSON(target), "displays": list.map(displayJSON),
    "elements": elements,
  ]
  if region == nil { out["windows"] = windowList(exclude: exclude, displayList: list) }
  if includeText {
    out["text"] = collected.text
  }
  if region == nil, let app = targetApp {
    var front = appJSON(app)
    if let window, let title = axString(ax(window, kAXTitleAttribute)) { front["window"] = title }
    if let windowFrame { front["windowBounds"] = rectJSON(windowFrame) }
    front["frontmost"] = frontmost()?.processIdentifier == app.processIdentifier
    out["app"] = front
  }
  if let shot {
    out["image"] = shot.jpeg.base64EncodedString()
    out["width"] = shot.width
    out["height"] = shot.height
  }
  if let shotProblem { out["imageError"] = shotProblem }
  out["timings"] = ["captureMs": captureMs, "axMs": axMs, "totalMs": ms(since: started)]
  return out
}

// MARK: - Input

let source = CGEventSource(stateID: .hidSystemState)
let syntheticEventTag: Int64 = 0x5041524C // "PARL"

func post(_ event: CGEvent?) {
  guard let event else { return }
  Pulse.current?.touch()
  event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
  // macOS also reports the pointer where Scuba left it (a window opening under it, say), untagged. Measuring your
  // moves from here keeps those from looking like you grabbed the mouse.
  if ![.keyDown, .keyUp, .flagsChanged, .scrollWheel].contains(event.type) {
    stateLock.lock()
    lastPhysicalMouse = event.location
    stateLock.unlock()
  }
  event.post(tap: .cghidEventTap)
}

/// Glides the pointer to a point the way a fast hand does: quick off the mark, easing in. A trip right across the
/// screen takes about a tenth of a second.
func glide(to end: CGPoint, as type: CGEventType = .mouseMoved, button: CGMouseButton = .left, flags: CGEventFlags = [],
           atLeast shortest: Double = 0) throws {
  let start = currentMouse()
  var last = start
  let distance = hypot(end.x - start.x, end.y - start.y)
  let move = { (point: CGPoint) in
    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    // Apps that turn a view or a knob follow how far the mouse moved, not where it is.
    event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x.rounded() - last.x.rounded()))
    event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y.rounded() - last.y.rounded()))
    if !flags.isEmpty { event?.flags = flags }
    post(event)
    last = point
  }
  if distance > 2 {
    let frame = 0.004
    let steps = Int(max(shortest, min(0.11, 0.03 + distance / 18_000)) / frame)
    for step in 1..<max(2, steps) {
      if isTakeoverTripped() { throw fail("Stopped: You took control.") }
      let left = 1 - Double(step) / Double(steps)
      let t = 1 - left * left * left
      move(CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
      usleep(UInt32(frame * 1_000_000))
    }
  }
  move(end)
}

private func mouse(_ button: String) -> (down: CGEventType, dragged: CGEventType, up: CGEventType, which: CGMouseButton) {
  switch button {
  case "right": return (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right)
  case "middle": return (.otherMouseDown, .otherMouseDragged, .otherMouseUp, .center)
  default: return (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left)
  }
}

func click(_ point: CGPoint, button: String, count: Int, flags: CGEventFlags = []) throws {
  let mouse = mouse(button)
  try glide(to: point)
  usleep(10_000)
  holding(flags) {
    for n in 1...max(1, min(count, 3)) {
      for type in [mouse.down, mouse.up] {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: mouse.which)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
        if !flags.isEmpty { event?.flags = flags }
        post(event)
        if type == mouse.down { usleep(8_000) }
      }
      if n < count { usleep(30_000) }
    }
  }
}

/// Drags along a line of points the way a hand does: press, pull away, travel, and rest a moment before letting go, so
/// the app has picked the thing up and knows where it's over.
func drag(_ path: [CGPoint], button: String = "left", flags: CGEventFlags = []) throws {
  guard let from = path.first, path.count > 1 else { throw fail("A drag needs somewhere to start and somewhere to end.") }
  let mouse = mouse(button)
  let press = { (type: CGEventType, point: CGPoint) in
    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: mouse.which)
    event?.setIntegerValueField(.mouseEventClickState, value: 1)
    if !flags.isEmpty { event?.flags = flags }
    post(event)
  }
  try glide(to: from)
  usleep(10_000)
  try holding(flags) {
    press(mouse.down, from)
    // However it ends, the button comes back up.
    defer { press(mouse.up, currentMouse()) }
    usleep(60_000)
    for point in path.dropFirst() {
      try glide(to: point, as: mouse.dragged, button: mouse.which, flags: flags, atLeast: path.count > 3 ? 0.04 : 0.18)
    }
    for _ in 1...4 {
      usleep(20_000)
      press(mouse.dragged, currentMouse())
    }
  }
}

func scroll(at point: CGPoint, dy: Int, dx: Int, flags: CGEventFlags = []) throws {
  try glide(to: point)
  usleep(10_000)
  // Positive dy scrolls down the page, as a person reads.
  holding(flags) {
    let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
    if !flags.isEmpty { event?.flags = flags }
    post(event)
  }
}

// Virtual key codes for the key names the tool schema allows (US layout positions).
let keyCodes: [String: CGKeyCode] = [
  "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
  "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
  "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
  "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
  "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
  "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
  "left": 123, "right": 124, "down": 125, "up": 126, "arrowleft": 123, "arrowright": 124, "arrowdown": 125, "arrowup": 126,
  "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
  "f11": 103, "f12": 111,
]

// The number pad, which 3D and design apps give jobs of its own.
let padCodes: [String: CGKeyCode] = [
  "pad0": 82, "pad1": 83, "pad2": 84, "pad3": 85, "pad4": 86, "pad5": 87, "pad6": 88, "pad7": 89, "pad8": 91, "pad9": 92,
  "pad.": 65, "pad+": 69, "pad-": 78, "pad*": 67, "pad/": 75, "padenter": 76,
]

let modifierFlags: [String: CGEventFlags] = [
  "cmd": .maskCommand, "command": .maskCommand, "meta": .maskCommand, "shift": .maskShift,
  "alt": .maskAlternate, "option": .maskAlternate, "opt": .maskAlternate, "ctrl": .maskControl,
  "control": .maskControl, "fn": .maskSecondaryFn,
]

/// The keys that hold each modifier down on a keyboard.
private let modifierKeys: [(flag: CGEventFlags, key: CGKeyCode)] = [
  (.maskControl, 59), (.maskShift, 56), (.maskAlternate, 58), (.maskCommand, 55), (.maskSecondaryFn, 63),
]

/// Holds modifier keys down around some work, pressing them for real: some apps follow the keys, not the flags on a click.
func holding(_ flags: CGEventFlags, _ work: () throws -> Void) rethrows {
  let held = modifierKeys.filter { flags.contains($0.flag) }
  var down: CGEventFlags = []
  let press = { (key: CGKeyCode, isDown: Bool) in
    let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
    event?.flags = down
    post(event)
  }
  for (flag, key) in held {
    down.insert(flag)
    press(key, true)
  }
  defer {
    for (flag, key) in held.reversed() {
      down.remove(flag)
      press(key, false)
    }
  }
  if !held.isEmpty { usleep(4_000) }
  try work()
}

func pressKey(_ combo: String) throws {
  var parts = combo.lowercased().split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
  if parts.suffix(2) == ["pad", ""] { parts = parts.dropLast(2) + ["pad+"] }
  var flags: CGEventFlags = []
  var key: CGKeyCode?
  for (index, part) in parts.enumerated() {
    let name = part.isEmpty && index == parts.count - 1 ? "=" : part  // "cmd++" ends with an empty part
    if let flag = modifierFlags[name], index < parts.count - 1 {
      flags.insert(flag)
    } else if let code = keyCodes[name] ?? padCodes[name] {
      key = code
    } else {
      throw fail("Unknown key \(part) in \(combo).")
    }
  }
  guard let key else { throw fail("No key in \(combo).") }
  if padCodes.values.contains(key) { flags.insert(.maskNumericPad) }
  if key == keyCodes["return"], flags.isEmpty { awaitTyped() }
  holding(flags) {
    for isDown in [true, false] {
      let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
      event?.flags = flags
      post(event)
      usleep(isDown ? 6_000 : 0)
    }
  }
}

/// Pastes text in one go, so an app that adds its own brackets and indents as you type can't change it. What was on the
/// clipboard comes back afterwards.
func paste(_ text: String) throws {
  awaitFocus()
  let board = NSPasteboard.general
  let before = (board.pasteboardItems ?? []).map { item in
    let copy = NSPasteboardItem()
    for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
    return copy
  }
  board.clearContents()
  let item = NSPasteboardItem()
  item.setString(text, forType: .string)
  // Clipboard managers leave out what's marked like this.
  item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
  board.writeObjects([item])
  let ours = board.changeCount
  try pressKey("cmd+v")
  usleep(350_000)
  guard board.changeCount == ours else { return }
  board.clearContents()
  if !before.isEmpty { board.writeObjects(before) }
}

/// Types a character at a time, as a keyboard does, so fields that read single keys (dates, codes, search) work too.
/// Each key gets a screen refresh of its own (8 ms, one frame at 120 Hz), so what's typed shows up as it goes in.
func typeText(_ text: String, submit: Bool) throws {
  awaitFocus()
  for character in text {
    if isTakeoverTripped() { throw fail("Stopped: You took control.") }
    if character == "\n" { try pressKey("shift+return"); continue }
    if character == "\t" { try pressKey("tab"); continue }
    let units = Array(String(character).utf16)
    for down in [true, false] {
      let event = CGEvent(keyboardEventSource: source, virtualKey: keyCodes[character.lowercased()] ?? 0, keyDown: down)
      event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
      event?.flags = []
      post(event)
    }
    usleep(8_000)
  }
  if !text.isEmpty { takenIn = Date().addingTimeInterval(text.contains(" ") ? 0.4 : 0.15) }
  if submit { try pressKey("return") }
}

/// When a field has taken in the last thing typed: sooner for a word than for a sentence.
private var takenIn: Date?

/// Return straight after typing gives the field a moment to take in the words first: a date it reads out of them, or a
/// suggestion it's looking up, is lost otherwise.
private func awaitTyped() {
  guard let left = takenIn?.timeIntervalSinceNow else { return }
  takenIn = nil
  if left > 0 { usleep(UInt32(left * 1_000_000)) }
}

/// What had the keyboard before the last click or key press, and how long that may take to move it.
private var focusMoving: (from: AXUIElement?, until: Date)?

private func expectFocusToMove(within seconds: Double) {
  focusMoving = (focusedControl(), Date().addingTimeInterval(seconds))
}

/// Typing straight after a click or shortcut waits a moment for the keyboard to land where that put it. In a list it
/// waits longer, for the name that's about to open for typing: letters a list gets only move its selection.
private func awaitFocus() {
  guard let (before, until) = focusMoving else { return }
  focusMoving = nil
  waitUntil(seconds: max(0, until.timeIntervalSinceNow)) {
    guard let now = focusedControl() else { return false }
    return before.map { !CFEqual($0, now) } ?? true
  }
  let inList = { (control: AXUIElement) in axString(ax(control, kAXRoleAttribute)).map(listRoles.contains) ?? false }
  guard let before, focusedControl().map(inList) ?? inList(before) else { return }
  // An app too busy making the new item to answer is still on its way there.
  waitUntil(seconds: 1.5) { focusedControl().map { !inList($0) } ?? false }
}

private let listRoles: Set<String> = [kAXListRole, kAXOutlineRole, kAXTableRole, kAXBrowserRole, kAXRowRole, kAXCellRole]

func refNumber(_ raw: Any?) throws -> Int {
  if let n = raw as? Int { return n }
  if let s = raw as? String, let n = Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "@eE[] "))) { return n }
  throw fail("Give a ref like e12 from the last screen read.")
}

func lookup(_ raw: Any?) throws -> Ref {
  let number = try refNumber(raw)
  stateLock.lock()
  let found = refs[number]
  stateLock.unlock()
  guard let ref = found else { throw fail("e\(number) isn't on the last screen read. Read the screen again.") }
  return ref
}

/// The control a ref stands for, to act on. An app can rebuild a control after the look, as Finder does a folder's row
/// once something is moved into it; then it's the one that has taken its place.
func live(_ raw: Any?) throws -> Ref {
  let ref = try lookup(raw)
  return axFrame(ref.element) == nil ? rebuilt(ref) ?? ref : ref
}

/// Where a control is now: things move between the look and the click, and may have scrolled out of view.
func spot(_ ref: Ref) throws -> CGPoint {
  guard let frame = axFrame(ref.element) else { throw fail("\(ref.name) is no longer there.") }
  let center = CGPoint(x: frame.midX, y: frame.midY)
  guard let app = frontmost(), let window = mainWindow(of: app.processIdentifier).flatMap(axFrame), !window.contains(center),
    AXUIElementPerformAction(ref.element, "AXScrollToVisible" as CFString) == .success else { return center }
  usleep(80_000)
  return axFrame(ref.element).map { CGPoint(x: $0.midX, y: $0.midY) } ?? center
}

/// Clicks a control with the mouse, or presses it directly when another app's window is in the way.
func clickRef(_ ref: Ref, button: String, count: Int, flags: CGEventFlags = []) throws {
  let target = try spot(ref)
  var owner: pid_t = 0, above: pid_t = 0
  var hit: AXUIElement?
  AXUIElementGetPid(ref.element, &owner)
  if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(target.x), Float(target.y), &hit) == .success, let hit {
    AXUIElementGetPid(hit, &above)
  }
  if above != 0, above != owner, button == "left", count == 1, flags.isEmpty {
    try glide(to: target)
    if AXUIElementPerformAction(ref.element, kAXPressAction as CFString) == .success { return }
  }
  if ref.role == kAXMenuItemRole, !openMenus().isEmpty {
    // A menu takes the click only once it has lit up the item under the pointer.
    try glide(to: target)
    waitUntil(seconds: 0.4) { (ax(ref.element, kAXSelectedAttribute) as? Bool) == true }
  }
  try click(target, button: button, count: count, flags: flags)
}

/// Replaces what's in a field: clicks into it, selects what's there and types. A slider is set to the number.
func fill(_ ref: Ref, with text: String) throws {
  if ref.role == kAXSliderRole { return try slide(ref, to: text) }
  try clickRef(ref, button: "left", count: 1)
  waitUntil(seconds: 0.3) { (ax(ref.element, kAXFocusedAttribute) as? Bool) == true }
  if let value = axString(ax(ref.element, kAXValueAttribute)), !value.isEmpty { try pressKey("cmd+a") }
  if text.isEmpty { try pressKey("delete") }
  try typeText(text, submit: false)
}

/// Sets a slider the way accessibility tools do, with the pointer brought to it so you see which one. "30%" means
/// 30% of the way along, whatever the slider's own scale.
private func slide(_ ref: Ref, to text: String) throws {
  guard let wanted = Double(text.filter { "0123456789.-".contains($0) }) else { throw fail("\(ref.name) is a slider; give it a number.") }
  let low = (ax(ref.element, kAXMinValueAttribute) as? NSNumber)?.doubleValue ?? 0
  let high = (ax(ref.element, kAXMaxValueAttribute) as? NSNumber)?.doubleValue ?? 100
  let value = min(max(text.contains("%") ? low + (high - low) * wanted / 100 : wanted, low), high)
  try glide(to: spot(ref))
  let now = { (ax(ref.element, kAXValueAttribute) as? NSNumber)?.doubleValue }
  let close = { now().map { abs($0 - value) <= max((high - low) * 0.02, 0.0001) } ?? false }
  guard AXUIElementSetAttributeValue(ref.element, kAXValueAttribute as CFString, value as CFNumber) == .success,
    waitUntil(seconds: 0.5, ready: close)
  else { throw fail("\(ref.name) wouldn't take \(text); drag it instead.") }
}

/// Chooses from a dropdown, in any app or page that lists its options, and makes sure the choice landed.
func pick(_ option: String, from ref: Ref) throws {
  let landed = { axString(ax(ref.element, kAXValueAttribute)).map { mentions($0, option) } ?? true }
  for _ in 1...2 {
    try choose(option, from: ref)
    // Until the menu has gone, the next click is lost.
    if waitUntil(seconds: 0.8, ready: { openMenus().isEmpty && landed() }) { return }
    if !openMenus().isEmpty { try pressKey("escape") }
  }
  if !landed() { throw fail("\(ref.name) didn't change to \"\(option)\".") }
}

/// Opens a dropdown and clicks the option.
private func choose(_ option: String, from ref: Ref) throws {
  try clickRef(ref, button: "left", count: 1)
  let clicked = Date()
  var onScreen: Ref?, listed: Ref?
  waitUntil(seconds: 1.2) {
    if let menu = openMenus().first {
      onScreen = menuItem(saying: option, under: menu)
      return onScreen != nil
    }
    // The page can list the options before its menu is drawn. Choosing from the list then leaves the menu open.
    listed = menuItem(saying: option, under: ref.element)
    if listed != nil { return Date().timeIntervalSince(clicked) > 0.4 }
    onScreen = controlNow(saying: option, besides: ref.element)
    return onScreen != nil
  }
  let menu = openMenus().first.flatMap(axFrame)
  if let choice = onScreen, menu?.contains(CGPoint(x: choice.frame.midX, y: choice.frame.midY)) ?? true {
    try clickRef(choice, button: "left", count: 1)
  } else if let choice = onScreen ?? listed {
    guard AXUIElementPerformAction(choice.element, kAXPressAction as CFString) == .success else { throw fail("\"\(option)\" couldn't be picked.") }
  } else {
    let offered = menuItems(under: openMenus().first ?? ref.element).prefix(30).map(\.says).joined(separator: ", ")
    try pressKey("escape")
    throw fail("\(ref.name) has no option saying \"\(option)\"." + (offered.isEmpty ? "" : " It has: \(offered)."))
  }
}

func point(_ args: [String: Any], _ xKey: String, _ yKey: String) throws -> CGPoint {
  guard let x = (args[xKey] as? NSNumber)?.doubleValue, let y = (args[yKey] as? NSNumber)?.doubleValue else {
    throw fail("\(xKey) and \(yKey) are needed.")
  }
  let space = args["space"] as? String
  if space == "screen" { return CGPoint(x: x, y: y) }
  if space == "normalized" {
    let bounds = currentLastShot()?.display ?? displays().first?.bounds ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    let nx = min(max(x, 0), 1000) / 1000.0
    let ny = min(max(y, 0), 1000) / 1000.0
    return CGPoint(x: bounds.minX + CGFloat(nx) * bounds.width, y: bounds.minY + CGFloat(ny) * bounds.height)
  }
  return try toScreen(x, y)
}

/// A spot an action gives: a control's ref, or x and y.
func place(_ target: [String: Any]) throws -> CGPoint {
  target["ref"] != nil ? try spot(try live(target["ref"])) : try point(target, "x", "y")
}

/// The modifier keys an action holds down.
func heldKeys(_ action: [String: Any]) -> CGEventFlags {
  CGEventFlags((action["hold"] as? [String] ?? []).compactMap { modifierFlags[$0] })
}

func guiStep(_ action: [String: Any], showHud: Bool) throws -> [String: Any] {
  let type = action["type"] as? String ?? ""
  let button = (action["button"] as? String) ?? "left"
  let count = (action["count"] as? Int) ?? 1
  let flags = heldKeys(action)
  let label = action["label"] as? String
  let wantsHud = showHud || (action["hud"] as? Bool == true)
  switch type {
  case "click_ref":
    let ref = try live(action["ref"])
    if wantsHud {
      let center = CGPoint(x: ref.frame.midX, y: ref.frame.midY)
      let bounds = displayBoundsFor(center)
      DispatchQueue.main.async { _ = hudHighlightOnMain(target: .rect(ref.frame), on: bounds, label: label, durationMs: 900) }
    }
    expectFocusToMove(within: 0.06)
    try clickRef(ref, button: button, count: count, flags: flags)
    return ["done": "clicked"]
  case "click":
    let pt = try point(action, "x", "y")
    if wantsHud {
      let bounds = displayBoundsFor(pt)
      DispatchQueue.main.async { _ = hudHighlightOnMain(target: .point(pt), on: bounds, label: label, durationMs: 900) }
    }
    expectFocusToMove(within: 0.06)
    try click(pt, button: button, count: count, flags: flags)
    return ["done": "clicked"]
  case "type":
    try typeText(action["text"] as? String ?? "", submit: (action["submit"] as? Bool) ?? false)
    return ["done": "typed"]
  case "paste":
    try paste(action["text"] as? String ?? "")
    return ["done": "pasted"]
  case "move":
    try glide(to: try place(action))
    return ["done": "moved"]
  case "snap":
    return ["done": try snap(action)]
  case "record":
    return ["done": try record(action)]
  case "camera":
    return ["done": try seeCamera()]
  case "wait_for_sound":
    return ["done": try waitForSound(action)]
  case "fill":
    try fill(try field(action, of: fieldRoles), with: action["text"] as? String ?? "")
    return ["done": "filled"]
  case "pick":
    try pick(action["option"] as? String ?? "", from: try field(action, of: dropdownRoles))
    return ["done": "picked"]
  case "key":
    for combo in (action["combo"] as? String ?? "").split(separator: " ") {
      expectFocusToMove(within: 0.15)
      try pressKey(String(combo))
      usleep(4_000)
    }
    return ["done": "pressed"]
  case "scroll":
    let at = action["x"] != nil ? try point(action, "x", "y") : currentMouse()
    try scroll(at: at, dy: (action["dy"] as? Int) ?? 0, dx: (action["dx"] as? Int) ?? 0, flags: flags)
    return ["done": "scrolled"]
  case "drag":
    let path = try (action["points"] as? [[String: Any]] ?? []).map(place)
    if wantsHud, let from = path.first, let to = path.last {
      let bounds = displayBoundsFor(from)
      DispatchQueue.main.async { _ = hudHighlightOnMain(target: .drag(from, to), on: bounds, label: label, durationMs: 1100) }
    }
    try drag(path, button: button, flags: flags)
    return ["done": "dragged"]
  case "open":
    return ["done": try openThing(action["target"] as? String ?? "", with: action["app"] as? String)]
  case "click_text":
    return ["done": try clickText(action, hud: wantsHud)]
  case "wait_for":
    return ["done": try waitFor(action)]
  case "watch":
    return ["output": try watch(action)]
  case "wait_for_change":
    return ["done": try waitForChange(action)]
  case "wait":
    let longest = Double(min(max((action["ms"] as? Int) ?? 1_500, 0), 5_000)) / 1_000
    if let pulse = Pulse.current { _ = pulse.settle(atMost: longest) } else { usleep(UInt32(longest * 1_000_000)) }
    return ["done": "waited"]
  default:
    throw fail("That isn't something Scuba can do.")
  }
}

func currentMouse() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

private func focusedControl() -> AXUIElement? {
  // Set on the system-wide element, a time limit would apply to everything Scuba reads, so it's set on the app.
  guard let front = frontmost() else { return nil }
  let app = AXUIElementCreateApplication(front.processIdentifier)
  AXUIElementSetMessagingTimeout(app, 0.05)
  guard let value = ax(app, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
  return (value as! AXUIElement)
}

func guiAction(_ args: [String: Any]) throws -> [String: Any] {
  let steps = (args["actions"] as? [[String: Any]]) ?? [args]
  let showHud = (args["hud"] as? Bool) ?? false
  beginActionWindow()
  defer { endActionWindow() }
  var results: [[String: Any]] = []
  for (index, step) in steps.enumerated() {
    if isTakeoverTripped() {
      let message = "Stopped: You took control."
      if steps.count == 1 { throw fail(message) }
      return ["results": results, "failedAt": index, "error": message]
    }
    do {
      results.append(try guiStep(step, showHud: showHud))
    } catch {
      let message = (error as? Failure)?.message ?? error.localizedDescription
      if steps.count == 1 { throw error }
      return ["results": results, "failedAt": index, "error": message]
    }
  }
  return ["results": results]
}

// MARK: - Windows

func placement(_ name: String, in area: CGRect) -> CGRect {
  switch name {
  case "left": return CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
  case "right": return CGRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height)
  case "top": return CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height / 2)
  case "bottom": return CGRect(x: area.minX, y: area.midY, width: area.width, height: area.height / 2)
  case "center":
    let w = area.width * 0.7, h = area.height * 0.8
    return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
  default: return area
  }
}

func manageWindows(_ args: [String: Any]) throws -> [String: Any] {
  let action = args["action"] as? String ?? "focus"
  let list = displays()
  func appNamed(_ key: String) throws -> NSRunningApplication {
    let name = args[key] as? String ?? ""
    if name.isEmpty, key == "app", let app = frontmost() { return app }
    if let app = runningApp(name) { return app }
    _ = try openThing(name)
    guard let app = runningApp(name) ?? frontmost() else { throw fail("\(name) didn't open.") }
    return app
  }
  func area(for window: AXUIElement?) -> CGRect {
    if let index = args["display"] as? Int, let d = list.first(where: { $0.index == index }) { return d.visible }
    if let window, let frame = axFrame(window), let d = display(containing: CGPoint(x: frame.midX, y: frame.midY), in: list) { return d.visible }
    return list.first?.visible ?? .zero
  }
  switch action {
  case "focus":
    let app = try appNamed("app")
    bringForward(app)
    if let window = mainWindow(of: app.processIdentifier) { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
    return ["app": appJSON(app)]
  case "hide":
    let app = try appNamed("app")
    app.hide()
    return ["app": appJSON(app)]
  case "minimize":
    let app = try appNamed("app")
    guard let window = mainWindow(of: app.processIdentifier) else { throw fail("\(app.localizedName ?? "That app") has no window.") }
    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    return ["app": appJSON(app)]
  case "tile", "move":
    let app = try appNamed("app")
    guard let window = mainWindow(of: app.processIdentifier) else { throw fail("\(app.localizedName ?? "That app") has no window.") }
    var frame: CGRect
    if action == "move", let x = (args["x"] as? NSNumber)?.doubleValue, let y = (args["y"] as? NSNumber)?.doubleValue {
      let current = axFrame(window) ?? .zero
      frame = CGRect(x: x, y: y, width: (args["w"] as? NSNumber)?.doubleValue ?? current.width, height: (args["h"] as? NSNumber)?.doubleValue ?? current.height)
    } else {
      frame = placement(args["placement"] as? String ?? "full", in: area(for: window))
    }
    withPlainUI(app.processIdentifier) { setFrame(window, frame) }
    bringForward(app)
    return ["app": appJSON(app), "bounds": rectJSON(axFrame(window) ?? frame)]
  case "side_by_side":
    let first = try appNamed("app")
    let second = try appNamed("app2")
    guard let a = mainWindow(of: first.processIdentifier), let b = mainWindow(of: second.processIdentifier) else {
      throw fail("Both apps need a window open.")
    }
    let space = area(for: a)
    withPlainUI(first.processIdentifier) { setFrame(a, placement("left", in: space)) }
    withPlainUI(second.processIdentifier) { setFrame(b, placement("right", in: space)) }
    bringForward(second)
    bringForward(first)
    return ["left": appJSON(first), "right": appJSON(second)]
  default:
    throw fail("Unknown window action \(action).")
  }
}

// MARK: - Permissions

func permissions() -> [String: Any] {
  let microphone: String
  switch AVCaptureDevice.authorizationStatus(for: .audio) {
  case .authorized: microphone = "granted"
  case .denied, .restricted: microphone = "denied"
  default: microphone = "not-determined"
  }
  return [
    "accessibility": AXIsProcessTrusted(), "screenRecording": CGPreflightScreenCaptureAccess(),
    "inputMonitoring": CGPreflightListenEventAccess(), "microphone": microphone,
  ]
}

func requestPermission(_ kind: String) -> [String: Any] {
  switch kind {
  case "accessibility":
    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
  case "screenRecording":
    _ = CGRequestScreenCaptureAccess()
  case "inputMonitoring":
    _ = CGRequestListenEventAccess()
  default:
    break
  }
  return permissions()
}

// MARK: - Control+Space hotkey + Human takeover detection

var hotkeyTap: CFMachPort?
var hotkeyMonitor: Any?
var hotkeyWanted = false
var takeoverArmed = false
var actionActiveCount = 0
var takeoverTripped = false
var takeoverTrippedAt: TimeInterval = 0
var lastEscapeAt: TimeInterval = 0
var lastPhysicalMouse: CGPoint?
var swallowingSpace = false
let spaceKey: Int64 = 49
let escapeKey: Int64 = 53
let otherModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskSecondaryFn]

func isTakeoverTripped() -> Bool {
  stateLock.lock()
  let tripped = takeoverTripped
  stateLock.unlock()
  return tripped
}

func beginActionWindow() {
  let now = ProcessInfo.processInfo.systemUptime
  stateLock.lock()
  actionActiveCount += 1
  if now - takeoverTrippedAt > 0.3 {
    takeoverTripped = false
  }
  lastPhysicalMouse = nil
  stateLock.unlock()
}

func endActionWindow() {
  stateLock.lock()
  actionActiveCount = max(0, actionActiveCount - 1)
  stateLock.unlock()
}

func tripTakeover(reason: String) {
  if !standDown() { emit(["event": "takeover", "reason": reason]) }
}

/// Keeps Scuba's hands off until the next request. True when it had only just been told.
@discardableResult
func standDown() -> Bool {
  let now = ProcessInfo.processInfo.systemUptime
  return stateLock.withLock {
    defer {
      takeoverTripped = true
      takeoverTrippedAt = now
    }
    return now - takeoverTrippedAt < 0.35
  }
}

func handlePhysicalInput(type: CGEventType, keyCode: Int64, location: CGPoint) {
  stateLock.lock()
  let armed = takeoverArmed
  let acting = actionActiveCount > 0
  stateLock.unlock()
  // Clicking or typing means you've seen what Scuba pointed out and carried on; the app ignores it while a job runs.
  if type != .mouseMoved { emit(["event": "carry_on"]) }
  guard armed else { return }

  let now = ProcessInfo.processInfo.systemUptime
  if type == .keyDown && keyCode == escapeKey {
    stateLock.lock()
    let delta = now - lastEscapeAt
    lastEscapeAt = now
    stateLock.unlock()
    if delta > 0.02 && delta < 0.45 {
      stateLock.lock()
      lastEscapeAt = 0
      stateLock.unlock()
      tripTakeover(reason: "escape")
    }
    return
  }

  // Typing anywhere but Scuba's own box while it works means you've taken over: its keys would land in what you're
  // writing.
  if type == .keyDown {
    if frontApp()?.processIdentifier != getpid() { tripTakeover(reason: "keyboard") }
    return
  }

  guard acting else { return }
  if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
    tripTakeover(reason: "mouse")
    return
  }
  if type == .mouseMoved {
    stateLock.lock()
    let prev = lastPhysicalMouse
    if prev == nil { lastPhysicalMouse = location }
    stateLock.unlock()
    if let prev {
      let dist = hypot(location.x - prev.x, location.y - prev.y)
      if dist > 20 {
        stateLock.lock()
        lastPhysicalMouse = location
        stateLock.unlock()
        tripTakeover(reason: "mouse")
      }
    }
  }
}

/// Whether this key press is Control+Space with no other modifier.
func isHotkey(keyCode: Int64, flags: CGEventFlags) -> Bool {
  keyCode == spaceKey && flags.contains(.maskControl) && flags.intersection(otherModifiers).isEmpty
}

func ensureInputTap() -> [String: Any] {
  if let tap = hotkeyTap {
    if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
    return ["mode": "eventTap"]
  }
  if hotkeyMonitor != nil { return ["mode": "monitor"] }
  let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
    | (1 << CGEventType.mouseMoved.rawValue)
    | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.otherMouseDown.rawValue)
  let tap: CFMachPort? = onMain {
    // An active tap, so Control+Space reaches Scuba alone and nothing else (like the input source switcher) reacts.
    CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
      callback: { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
          if let tap = hotkeyTap { CGEvent.tapEnable(tap: tap, enable: true) }
          return Unmanaged.passUnretained(event)
        }
        // Ignore our own synthetic CGEvents.
        if event.getIntegerValueField(.eventSourceUserData) == syntheticEventTag {
          return Unmanaged.passUnretained(event)
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        switch type {
        case .keyDown:
          if hotkeyWanted && isHotkey(keyCode: keyCode, flags: event.flags) {
            swallowingSpace = true
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { emit(["event": "hotkey", "key": "control_space"]) }
            return nil
          }
          handlePhysicalInput(type: type, keyCode: keyCode, location: event.location)
        case .keyUp:
          if keyCode == spaceKey && swallowingSpace {
            swallowingSpace = false
            return nil
          }
        case .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown:
          handlePhysicalInput(type: type, keyCode: 0, location: event.location)
        default:
          break
        }
        return Unmanaged.passUnretained(event)
      }, userInfo: nil)
  }
  if let tap {
    onMain {
      let loopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
      CFRunLoopAddSource(CFRunLoopGetMain(), loopSource, .commonModes)
      CGEvent.tapEnable(tap: tap, enable: true)
    }
    hotkeyTap = tap
    return ["mode": "eventTap"]
  }
  // Without Input Monitoring, a global monitor works with Accessibility alone.
  guard AXIsProcessTrusted() else { return ["mode": "none", "error": "Allow Scuba in Input Monitoring or Accessibility for hotkeys and takeover."] }
  hotkeyMonitor = onMain {
    NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown]) { event in
      if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == syntheticEventTag { return }
      if event.type == .keyDown {
        let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        if hotkeyWanted && !event.isARepeat && isHotkey(keyCode: Int64(event.keyCode), flags: flags) {
          emit(["event": "hotkey", "key": "control_space"])
          return
        }
        handlePhysicalInput(type: .keyDown, keyCode: Int64(event.keyCode), location: NSEvent.mouseLocation)
      } else if event.type == .mouseMoved {
        handlePhysicalInput(type: .mouseMoved, keyCode: 0, location: NSEvent.mouseLocation)
      } else {
        handlePhysicalInput(type: .leftMouseDown, keyCode: 0, location: NSEvent.mouseLocation)
      }
    }
  }
  return ["mode": hotkeyMonitor == nil ? "none" : "monitor"]
}

func releaseInputTapIfUnused() {
  guard !hotkeyWanted && !takeoverArmed else { return }
  onMain {
    if let tap = hotkeyTap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    if let monitor = hotkeyMonitor { NSEvent.removeMonitor(monitor) }
  }
  hotkeyTap = nil
  hotkeyMonitor = nil
  swallowingSpace = false
}

func startHotkey() -> [String: Any] {
  hotkeyWanted = true
  return ensureInputTap()
}

func stopHotkey() {
  hotkeyWanted = false
  swallowingSpace = false
  releaseInputTapIfUnused()
}

func startTakeover() -> [String: Any] {
  stateLock.lock()
  takeoverArmed = true
  takeoverTripped = false
  lastEscapeAt = 0
  lastPhysicalMouse = nil
  stateLock.unlock()
  return ensureInputTap()
}

@discardableResult
func stopTakeover() -> [String: Any] {
  stateLock.lock()
  takeoverArmed = false
  takeoverTripped = false
  lastEscapeAt = 0
  lastPhysicalMouse = nil
  stateLock.unlock()
  releaseInputTapIfUnused()
  return ["stopped": true]
}

