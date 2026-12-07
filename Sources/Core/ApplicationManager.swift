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
    let name = appName.lowercased().hasSuffix(".app") ? appName : "\(appName).app"
    return installedDirectories.lazy.compactMap {
      installedBundle(at: $0.appendingPathComponent(name))?.path
    }.first
  }

  public static func resolveArgument(_ argument: String) -> URL? {
    if argument.contains("/") { return applicationBundle(at: URL(fileURLWithPath: argument)) }
    return resolve(argument).map { URL(fileURLWithPath: $0) }
  }

  public static func resolveInstalledBundle(identifier: String) -> URL? {
    let candidates = installedBundles(identifier: identifier)
    return candidates.count == 1 ? candidates.first : nil
  }

  private static func installedBundles(identifier: String) -> Set<URL> {
    Set(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)
      .compactMap(installedBundle)
      .filter { Bundle(url: $0)?.bundleIdentifier == identifier })
  }

  public static func resolveTargetBundle(_ argument: String) -> URL? {
    guard !argument.isEmpty else { return nil }
    if argument.contains("/") { return applicationBundle(at: URL(fileURLWithPath: argument)) }
    let identified = installedBundles(identifier: argument)
    guard identified.isEmpty else { return identified.count == 1 ? identified.first : nil }

    let name = argument.lowercased().hasSuffix(".app") ? argument : "\(argument).app"
    let bundles = Set(installedDirectories.compactMap {
      installedBundle(at: $0.appendingPathComponent(name))
    })
    return bundles.count == 1 ? bundles.first : nil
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
    return canonical
  }

  public static func openOrFocus(_ appPath: String, ignoreMinimized: Bool = true) throws
    -> ApplicationOpenResult
  {
    guard let appURL = applicationBundle(at: URL(fileURLWithPath: appPath))
    else {
      print("Invalid application path")
      return .invalidPath
    }

    if let runningApp = NSWorkspace.shared.runningApplications.first(where: { matches($0, bundleAt: appURL) }) {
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
          NSWorkspace.shared.openApplication(
            at: appURL,
            configuration: NSWorkspace.OpenConfiguration())
          return .opened
        }

        // If app is already frontmost and has multiple windows, cycle through them
        if isAlreadyFrontmost {
          WindowManager.main.cycleAppWindows()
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

    NSWorkspace.shared.openApplication(
      at: appURL,
      configuration: NSWorkspace.OpenConfiguration())

    return .opened
  }
}
