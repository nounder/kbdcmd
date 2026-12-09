import AppKit

@MainActor
enum DesktopWindowChrome {
  static func apply(to window: NSWindow) {
    if !window.styleMask.contains(.fullSizeContentView) {
      let frame = window.frame
      window.styleMask.insert(.fullSizeContentView)
      // AppKit can otherwise subtract the titlebar height from an already-sized window.
      if window.frame != frame { window.setFrame(frame, display: false) }
    }
    window.toolbarStyle = .automatic
    window.titleVisibility = .visible
    window.titlebarSeparatorStyle = .line
    window.isOpaque = false
    window.backgroundColor = .clear
    window.titlebarAppearsTransparent = true
  }
}
