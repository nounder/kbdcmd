import ApplicationServices
import Cocoa
import Foundation

public enum ApplicationOpenResult {
  case invalidPath
  case opened
  case focused
}

public struct ApplicationManager {
  private static var installedDirectories: [URL] {
    [
      "/Applications",
      "/System/Applications",
      "/System/Applications/Utilities",
      FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
      "/System/Library/CoreServices",
      "/System/Library/CoreServices/Applications",
    ].map { URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath() }
  }

  public static func resolve(_ appName: String) -> String? {
    guard !appName.isEmpty, !appName.contains("/") else { return nil }
    return resolveTargetBundle(appName)?.path
  }

  public static func resolveArgument(_ argument: String) -> URL? {
    resolveTargetBundle(argument)
  }

  public static func resolveInstalledBundle(identifier: String) -> URL? {
    uniqueBundle(named: [], identified: installedBundles(identifier: identifier))
  }

  private static func installedBundles(identifier: String) -> Set<URL> {
    Set(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)
      .compactMap(installedBundle)
      .filter { Bundle(url: $0)?.bundleIdentifier == identifier })
  }

  public static func resolveTargetBundle(_ argument: String) -> URL? {
    resolveTargetBundle(argument, allowSystemIdentifierAlias: false)
  }

  public static func resolveTargetBundle(_ argument: String, allowSystemIdentifierAlias: Bool) -> URL? {
    guard !argument.isEmpty else { return nil }
    if argument.contains("/") { return applicationBundle(at: URL(fileURLWithPath: argument)) }
    let name = argument.lowercased().hasSuffix(".app") ? argument : "\(argument).app"
    let named = Set(installedDirectories.compactMap {
      installedBundle(at: $0.appendingPathComponent(name))
    })
    var identified = installedBundles(identifier: argument)
    if allowSystemIdentifierAlias {
      identified.formUnion(installedBundles(identifier: "com.apple.\(argument)").filter {
        $0.path.hasPrefix("/System/")
      })
    }
    return uniqueBundle(named: named, identified: identified)
  }

  static func uniqueBundle(named: Set<URL>, identified: Set<URL>) -> URL? {
    let candidates = named.union(identified)
    return candidates.count == 1 ? candidates.first : nil
  }

  public static func matches(_ app: NSRunningApplication, bundleAt url: URL) -> Bool {
    guard !app.isTerminated,
      app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path == url.path,
      let identifier = Bundle(url: url)?.bundleIdentifier
    else { return false }
    return app.bundleIdentifier == identifier
  }

  private static func installedBundle(at url: URL) -> URL? {
    guard let bundle = applicationBundle(at: url),
      installedDirectories.contains(where: { bundle.path.hasPrefix($0.path + "/") })
    else { return nil }
    return bundle
  }

  private static func applicationBundle(at url: URL) -> URL? {
    let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
    guard canonical.pathExtension.lowercased() == "app", let bundle = Bundle(url: canonical),
      bundle.bundleIdentifier != nil, let executable = bundle.executablePath,
      FileManager.default.isExecutableFile(atPath: executable)
    else { return nil }
    return URL(fileURLWithPath: canonical.path, isDirectory: true)
  }

  public static func openOrFocus(_ appPath: String, ignoreMinimized: Bool = true) throws
    -> ApplicationOpenResult
  {
    guard let appURL = applicationBundle(at: URL(fileURLWithPath: appPath))
    else {
      print("Invalid application path")
      return .invalidPath
    }

    if let app = runningApplication(at: appURL),
      let result = focusRunningApplication(app, ignoreMinimized: ignoreMinimized)
    {
      return result
    }
    NSWorkspace.shared.openApplication(at: appURL, configuration: .init())
    return .opened
  }

  @MainActor
  public static func openOrCycle(_ appURL: URL) async throws {
    if let app = runningApplication(at: appURL),
      let result = focusRunningApplication(app, ignoreMinimized: true)
    {
      if result == .opened {
        WindowManager.main.cycleAppWindows(for: app)
      }
      return
    }

    let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: .init())
    guard matches(app, bundleAt: appURL) else { return }
    WindowManager.main.cycleAppWindows(for: app)
  }

  private static func runningApplication(at url: URL) -> NSRunningApplication? {
    NSWorkspace.shared.runningApplications.first { matches($0, bundleAt: url) }
  }

  // A nil result asks the caller to open the bundle through NSWorkspace.
  private static func focusRunningApplication(
    _ runningApp: NSRunningApplication, ignoreMinimized: Bool
  ) -> ApplicationOpenResult? {
    let isAlreadyFrontmost = runningApp.isActive
    let axApp = AXUIElementCreateApplication(runningApp.processIdentifier)

    var axValue: AnyObject?
    let result = AXUIElementCopyAttributeValue(
      axApp, kAXWindowsAttribute as CFString, &axValue)

    if result == .success, let axWindows = axValue as? [AXUIElement] {
      // Filter out windows without a valid windowId (e.g., Finder's desktop which is AXScrollArea)
      // These are not real user-facing windows
      let realWindows = axWindows.filter { $0.containingWindowId() != nil }

      let hasNonMinimizedWindow = realWindows.contains { $0.get(Ax.minimizedAttr) != true }

      if !hasNonMinimizedWindow {
        // When ignoreMinimized is false, try to unminimize a window first
        if !ignoreMinimized,
          let windowToUnminimize = realWindows.first(where: { $0.get(Ax.minimizedAttr) == true })
        {
          windowToUnminimize.set(Ax.minimizedAttr, false)
          _ = windowToUnminimize.raise()
          runningApp.activate()
          return .focused
        }

        // No windows to unminimize (or ignoreMinimized is true), create a new window
        // Try to create a new window via menu first without activating
        // This prevents focusing windows in other workspaces before the new window is created
        if WindowManager.main.createNewWindowViaMenu(for: axApp) {
          // Activate after creating the window to focus the newly created window
          runningApp.activate()
          return .opened
        }
        // If menu approach failed (no File > New Window), activate and re-open the app
        // This handles apps like Calendar that don't have File > New Window
        // Calling openApplication on an already-running app shows its window
        runningApp.activate()
        return nil
      }

      // If app is already frontmost and has multiple windows, cycle through them
      if isAlreadyFrontmost {
        WindowManager.main.cycleAppWindows(for: runningApp)
        return .focused
      }
    } else {
      // If we can't get windows info, just activate the app
      runningApp.activate()
      return .focused
    }

    runningApp.activate()
    return .focused
  }
}
