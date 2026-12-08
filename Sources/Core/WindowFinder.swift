import AppKit
import Foundation

public enum WindowFinder {
  private struct AmbiguousApplication: LocalizedError {
    let query: String

    var errorDescription: String? {
      "More than one running app matches \(TerminalText.quoteField(query)). Use a unique app name or bundle ID."
    }
  }

  public static func isStandardWindow(_ axWindow: AXUIElement) -> Bool {
    guard axWindow.containingWindowId() != nil else { return false }

    if let role = axWindow.get(Ax.roleAttr), role != "AXWindow" {
      return false
    }

    if let subrole = axWindow.get(Ax.subroleAttr),
      ["AXSystemDialog", "AXDialog", "AXUnknown"].contains(subrole)
    {
      return false
    }

    guard let size = axWindow.get(Ax.sizeAttr) else { return false }
    if size.width < 100 || size.height < 100 {
      return false
    }

    return true
  }

  public static func standardWindows(of app: NSRunningApplication) -> [AXUIElement] {
    guard app.activationPolicy == .regular else { return [] }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let axWindows = axApp.get(Ax.windowsAttr) else { return [] }
    return axWindows.filter(isStandardWindow)
  }

  static func applicationIndex(
    matching query: String, in apps: [(name: String?, bundleID: String?)], allowingPartialMatch: Bool
  ) throws -> Int? {
    guard !query.isEmpty else { return nil }
    let name = query.lowercased().hasSuffix(".app") ? String(query.dropLast(4)) : query
    var matches = apps.indices.filter { apps[$0].bundleID?.caseInsensitiveCompare(query) == .orderedSame }
    if matches.isEmpty {
      matches = apps.indices.filter { apps[$0].name?.caseInsensitiveCompare(name) == .orderedSame }
    }
    if matches.isEmpty, allowingPartialMatch {
      matches = apps.indices.filter {
        apps[$0].name?.localizedCaseInsensitiveContains(query) == true
          || apps[$0].bundleID?.localizedCaseInsensitiveContains(query) == true
      }
    }
    guard matches.count <= 1 else { throw AmbiguousApplication(query: query) }
    return matches.first
  }

  public static func runningApplication(named query: String, allowingPartialMatch: Bool = false) throws
    -> NSRunningApplication?
  {
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    let names = apps.map { (name: $0.localizedName, bundleID: $0.bundleIdentifier) }
    return try applicationIndex(matching: query, in: names, allowingPartialMatch: allowingPartialMatch).map { apps[$0] }
  }

  public static func findWindowAndApp(app appFilter: String) throws -> (
    window: AXUIElement, app: NSRunningApplication
  )? {
    guard let app = try runningApplication(named: appFilter, allowingPartialMatch: true) else { return nil }
    return findWindowAndApp(pid: app.processIdentifier)
  }

  public struct AmbiguousWindowTitle: LocalizedError {
    let title: String

    public var errorDescription: String? {
      "Multiple windows match \(TerminalText.quoteField(title)). Use --cgid to select a window."
    }
  }

  public static func findWindowAndApp(title titleFilter: String) -> (
    window: AXUIElement, app: NSRunningApplication
  )? {
    try? uniqueWindowAndApp(title: titleFilter)
  }

  public static func uniqueWindowAndApp(title titleFilter: String) throws -> (
    window: AXUIElement, app: NSRunningApplication
  )? {
    var match: (window: AXUIElement, app: NSRunningApplication)?
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
      for window in standardWindows(of: app)
        where window.get(Ax.minimizedAttr) != true
          && (window.get(Ax.titleAttr) ?? "").localizedCaseInsensitiveContains(titleFilter)
      {
        guard match == nil else { throw AmbiguousWindowTitle(title: titleFilter) }
        match = (window, app)
      }
    }
    return match
  }

  public static func findWindowAndApp(pid: pid_t) -> (
    window: AXUIElement, app: NSRunningApplication
  )? {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
    guard let window = standardWindows(of: app).first(where: isActivatable) else { return nil }
    return (window, app)
  }

  public static func findWindowAndApp(cgid: CGWindowID) -> (
    window: AXUIElement, app: NSRunningApplication
  )? {
    for app in NSWorkspace.shared.runningApplications {
      guard app.activationPolicy == .regular else { continue }

      let axApp = AXUIElementCreateApplication(app.processIdentifier)
      guard let axWindows = axApp.get(Ax.windowsAttr) else { continue }

      if let window = axWindows.first(where: { $0.containingWindowId() == cgid }) {
        return (window, app)
      }
    }
    return nil
  }

  private static func isActivatable(_ window: AXUIElement) -> Bool {
    !(window.get(Ax.minimizedAttr) ?? false) && !(window.get(Ax.titleAttr) ?? "").isEmpty
  }
}
