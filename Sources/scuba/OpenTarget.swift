import AppKit

/// Both the voice shortcut and the engine resolve to the same native operation.
enum OpenTarget: Equatable {
  case application(URL)
  case folder(URL)

  private static let viewerID = "com.apple.finder"
  private static let searchRoots = [
    "/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
    "/System/Library/CoreServices"
  ].map { URL(fileURLWithPath: $0, isDirectory: true) }

  private static var standardFolders: [URL] {
    let fm = FileManager.default
    let user: [FileManager.SearchPathDirectory] = [.desktopDirectory, .documentDirectory, .downloadsDirectory,
      .moviesDirectory, .musicDirectory, .picturesDirectory]
    return fm.urls(for: .applicationDirectory, in: .localDomainMask)
      + user.flatMap { fm.urls(for: $0, in: .userDomainMask) }
  }

  static func named(_ name: String) -> Self? {
    let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, !value.contains("/") else { return nil }
    let installedName = value.lowercased().hasSuffix(".app") ? String(value.dropLast(4)) : value
    guard !installedName.isEmpty else { return nil }
    let matches = regularApps().filter {
      $0.localizedName?.caseInsensitiveCompare(installedName) == .orderedSame ||
      $0.bundleIdentifier?.caseInsensitiveCompare(value) == .orderedSame
    }
    let running = Set(matches.compactMap { $0.bundleURL })
    if running.count == 1, let url = running.first { return .application(url) }
    guard running.isEmpty else { return nil }
    if let folder = standardFolders.first(where: {
      $0.lastPathComponent.caseInsensitiveCompare(value) == .orderedSame ||
      FileManager.default.displayName(atPath: $0.path).caseInsensitiveCompare(value) == .orderedSame
    }) { return .folder(folder) }
    let urls = Set(searchRoots.compactMap { root -> URL? in
      let url = root.appendingPathComponent(installedName).appendingPathExtension("app")
      return validApp(url) ? url.resolvingSymlinksInPath() : nil
    })
    guard urls.count == 1, let url = urls.first else { return nil }
    return .application(url)
  }

  private static func validApp(_ url: URL) -> Bool {
    guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url) else { return false }
    return bundle.bundleIdentifier != nil && bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL"
  }

  static func resolve(_ query: String, folderOnly: Bool = false) throws -> Self {
    let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.hasPrefix("/") || name.hasPrefix("~/") {
      let url = URL(fileURLWithPath: (name as NSString).expandingTildeInPath).standardizedFileURL
      if !folderOnly && validApp(url) { return .application(url) }
      let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
      guard info?.isDirectory == true, info?.isPackage != true else { throw fail("That folder isn’t available.") }
      return .folder(url)
    }
    if let target = named(name) {
      if folderOnly, case .application = target { throw fail("Expected a folder path.") }
      return target
    }
    if !folderOnly && name.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) {
      return .application(url)
    }
    // The engine may use a short product name. Accept whole-word suffixes
    // only when they identify a single installed application.
    if !folderOnly, !name.isEmpty {
      let apps = searchRoots.flatMap { root in
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                     options: .skipsHiddenFiles)) ?? []
      }
      if let url = uniqueSuffix(name, in: apps), validApp(url) { return .application(url) }
    }
    throw fail("Couldn't find a unique match for “\(name)”.")
  }

  static func uniqueSuffix(_ name: String, in urls: [URL]) -> URL? {
    let matches = Set(urls.filter {
      $0.pathExtension == "app" &&
        $0.deletingPathExtension().lastPathComponent.lowercased().hasSuffix(" " + name.lowercased())
    })
    return matches.count == 1 ? matches.first : nil
  }

  /// Finder is normally running even when only its desktop is visible.
  func destination(viewer: Bool, hasWindow: Bool, home: URL) -> Self {
    if case .application = self, viewer && !hasWindow { return .folder(home) }
    return self
  }

  static func hasWindow(_ pid: pid_t) -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return false }
    return list.contains {
      guard $0[kCGWindowOwnerPID as String] as? pid_t == pid,
            $0[kCGWindowLayer as String] as? Int == 0,
            let bounds = $0[kCGWindowBounds as String] as? [String: NSNumber] else { return false }
      return (bounds["Width"]?.intValue ?? 0) > 1 && (bounds["Height"]?.intValue ?? 0) > 1
    }
  }

  func open() throws -> NSRunningApplication {
    let url: URL
    switch self {
    case .application(let app): url = app
    case .folder:
      guard let viewer = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.viewerID) else {
        throw fail("The Mac’s file viewer is unavailable.")
      }
      url = viewer
    }
    guard let id = Bundle(url: url)?.bundleIdentifier else { throw fail("Invalid application.") }
    let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
      $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path
    }
    guard !Task.isCancelled && !isTakeoverTripped() else { throw fail("Stopped.") }
    let visible = existing.map { Self.hasWindow($0.processIdentifier) } ?? false
    let target = destination(viewer: id == Self.viewerID, hasWindow: visible, home: FileManager.default.homeDirectoryForCurrentUser)
    let app: NSRunningApplication
    switch target {
    case .folder(let folder):
      app = try requestOpen(url, folder: folder)
    case .application:
      if let existing, visible {
        bringForward(existing)
        app = existing
      } else {
        app = try requestOpen(url)
      }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 4
    repeat {
      guard !Task.isCancelled && !isTakeoverTripped() else { throw fail("Stopped.") }
      if frontmost()?.processIdentifier == app.processIdentifier, Self.hasWindow(app.processIdentifier) {
        if case .folder(let folder) = target {
          if Self.showing(folder, pid: app.processIdentifier) { return app }
        } else { return app }
      }
      Thread.sleep(forTimeInterval: 0.04)
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw fail("Couldn’t confirm a visible window for \(target.label).")
  }

  var label: String {
    switch self {
    case .application(let url): return url.deletingPathExtension().lastPathComponent
    case .folder(let url): return url.lastPathComponent
    }
  }

  private static func showing(_ folder: URL, pid: pid_t) -> Bool {
    guard let window = mainWindow(of: pid) else { return false }
    if let raw = axString(ax(window, kAXDocumentAttribute)), let url = URL(string: raw), url.isFileURL {
      return url.resolvingSymlinksInPath().standardizedFileURL.path == folder.resolvingSymlinksInPath().standardizedFileURL.path
    }
    guard let title = axString(ax(window, kAXTitleAttribute)) else { return false }
    return title == FileManager.default.displayName(atPath: folder.path) || title == folder.lastPathComponent
  }
}

private final class OpenReply: @unchecked Sendable {
  let done = DispatchSemaphore(value: 0)
  var app: NSRunningApplication?
  var error: Error?
}

func requestOpen(_ url: URL, folder: URL? = nil) throws -> NSRunningApplication {
  guard !Task.isCancelled, !isTakeoverTripped() else { throw fail("Stopped.") }
  let configuration = NSWorkspace.OpenConfiguration()
  configuration.activates = true
  let reply = OpenReply()
  let completion: @Sendable (NSRunningApplication?, Error?) -> Void = { app, error in
    reply.app = app
    reply.error = error
    reply.done.signal()
  }
  if let folder {
    NSWorkspace.shared.open([folder], withApplicationAt: url, configuration: configuration, completionHandler: completion)
  } else {
    NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: completion)
  }
  guard reply.done.wait(timeout: .now() + 8) == .success else { throw fail("macOS didn’t finish opening the app.") }
  guard let app = reply.app else { throw fail(reply.error?.localizedDescription ?? "The app couldn’t open.") }
  return app
}
