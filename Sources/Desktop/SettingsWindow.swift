import AppKit
import SwiftUI

@MainActor
final class SettingsWindowPresentation {
  private weak var window: NSWindow?
  private var shouldRaise = false

  func show(using openSettings: OpenSettingsAction) {
    shouldRaise = true
    NSApp.activate()
    openSettings()
    raiseWindowIfRequested()
  }

  func attach(to window: NSWindow) {
    self.window = window
    DesktopWindowChrome.apply(to: window)
    raiseWindowIfRequested()
  }

  private func raiseWindowIfRequested() {
    guard shouldRaise, let window else { return }
    shouldRaise = false
    // Let SwiftUI finish presenting the scene before ordering its window.
    DispatchQueue.main.async { [weak window] in
      guard let window else { return }
      window.makeKeyAndOrderFront(nil)
      window.orderFrontRegardless()
    }
  }
}

struct SettingsWindowReader: NSViewRepresentable {
  let presentation: SettingsWindowPresentation

  func makeNSView(context: Context) -> WindowView {
    let view = WindowView()
    view.presentation = presentation
    return view
  }

  func updateNSView(_ view: WindowView, context: Context) {}

  final class WindowView: NSView {
    weak var presentation: SettingsWindowPresentation?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let window { presentation?.attach(to: window) }
    }
  }
}
