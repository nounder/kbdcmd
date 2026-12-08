import Cocoa
import SwiftUI

/// Centralized manager for all overlays in the application.
/// Ensures mutual exclusivity and handles ESC key globally.
public class OverlayManager {
    public static let shared = OverlayManager()

    private var activeOverlay: ActiveOverlay?
    private var windowChangePublisher: WindowChangePublisher?
    private var hintFocusTimer: Timer?

    private enum ActiveOverlay {
        case hint(window: NSWindow)
        case keybindingAssignment(window: NSWindow)
        case windowSwitcher(window: NSWindow)
    }

    public var isAnyOverlayVisible: Bool {
        return activeOverlay != nil
    }

    /// Returns true if the active overlay is the window switcher (non-sticky)
    public var isWindowSwitcherVisible: Bool {
        if case .windowSwitcher = activeOverlay {
            return true
        }
        return false
    }

    private init() {}

    // MARK: - Show Methods

    /// Shows the hint overlay for accessibility elements
    public func showHintOverlay() {
        guard ShortcutFeature.clickHints.isEnabled else { return }
        hideActive()
        guard let target = AXInterface.HintTarget.capture() else { return }
        showHintLoading()
        guard case .hint(let loadingWindow) = activeOverlay else { return }

        hintFocusTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            if !target.isStillFocused() { self?.hideActive() }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak loadingWindow] in
            let elements = target.collectClickableElements()

            DispatchQueue.main.async {
                guard let self, let loadingWindow,
                    case .hint(let window) = self.activeOverlay, window === loadingWindow
                else { return }
                guard target.isStillFocused() else {
                    self.hideActive()
                    return
                }
                self.updateHintOverlayWithElements(elements, target: target)
            }
        }
    }

    /// Shows the keybinding assignment overlay for an app
    public func showKeybindingAssignmentOverlay(for appPath: String) {
        guard ShortcutFeature.appSwitching.isEnabled else { return }
        hideActive()

        // Cancel any pending window switcher overlay timer
        KeyListener.shared.cancelOverlayShow()

        let appName = (appPath as NSString).lastPathComponent.replacingOccurrences(
            of: ".app", with: "")
        let contentView = KeybindingAssignmentView(
            targetName: appName,
            isWindowMode: false,
            onKeyPress: { [weak self] char in
                Keybindings.shared.assignAppKeybinding(character: char, appPath: appPath)
                self?.hideActive()
            },
            onDismiss: { [weak self] in
                self?.hideActive()
            }
        )

        showOverlayWindow(with: contentView, type: .keybindingAssignment)
    }

    /// Shows the keybinding assignment overlay for a window
    public func showKeybindingAssignmentOverlay(forWindow windowId: CGWindowID, windowTitle: String)
    {
        guard ShortcutFeature.appSwitching.isEnabled else { return }
        hideActive()

        // Cancel any pending window switcher overlay timer
        KeyListener.shared.cancelOverlayShow()

        let contentView = KeybindingAssignmentView(
            targetName: windowTitle,
            isWindowMode: true,
            onKeyPress: { [weak self] char in
                Keybindings.shared.assignWindowKeybinding(
                    character: char, windowId: windowId, includeMinimized: true)
                self?.hideActive()
            },
            onDismiss: { [weak self] in
                self?.hideActive()
            }
        )

        showOverlayWindow(with: contentView, type: .keybindingAssignment)
    }

    /// Shows the window switcher overlay
    public func showWindowSwitcherOverlay() {
        guard ShortcutFeature.appSwitching.isEnabled else { return }
        guard activeOverlay == nil else {
            // Already showing, bring to front
            if case .windowSwitcher(let window) = activeOverlay {
                window.orderFrontRegardless()
            }
            return
        }

        let publisher = WindowChangePublisher()
        let contentView = WindowSwitcherView(
            publisher: publisher,
            onDismiss: { [weak self] in
                self?.hideActive()
            }
        )
        let hostingView = NSHostingView(rootView: contentView)

        // Get the screen containing the mouse cursor
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen =
            NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main

        guard let screen = targetScreen else { return }
        let screenFrame = screen.visibleFrame

        let windowWidth: CGFloat = 400
        let windowHeight = screenFrame.height
        // Position on the right side of the target screen
        let windowX = screenFrame.maxX - windowWidth
        let windowY = screenFrame.minY

        let window = NSWindow(
            contentRect: NSRect(x: windowX, y: windowY, width: windowWidth, height: windowHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        window.contentView = hostingView
        window.backgroundColor = .clear
        window.isOpaque = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = false
        window.orderFrontRegardless()

        activeOverlay = .windowSwitcher(window: window)
        windowChangePublisher = publisher
        publisher.startMonitoring()
    }

    // MARK: - Hide Methods

    func hideOverlay(for feature: ShortcutFeature) {
        switch (feature, activeOverlay) {
        case (.appSwitching, .windowSwitcher), (.appSwitching, .keybindingAssignment), (.clickHints, .hint):
            hideActive()
        default:
            break
        }
    }

    /// Hides the currently active overlay
    public func hideActive() {
        guard let overlay = activeOverlay else { return }
        hintFocusTimer?.invalidate()
        hintFocusTimer = nil

        switch overlay {
        case .hint(let window), .keybindingAssignment(let window):
            window.orderOut(nil)
        case .windowSwitcher(let window):
            windowChangePublisher?.stopMonitoring()
            windowChangePublisher = nil
            window.orderOut(nil)
        }

        activeOverlay = nil
    }

    // MARK: - Event Interception

    /// Intercepts events for the active overlay
    /// Returns true if the event was handled by an overlay
    public func interceptEvent(type: CGEventType, event: CGEvent) -> Bool {
        guard let overlay = activeOverlay else { return false }

        // Handle mouse clicks
        if type == .leftMouseDown {
            // Let SwiftUI handle clicks for most overlays
            // They will call onDismiss if clicking outside interactive elements
            return false
        }

        // Handle keyboard events
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

            // ESC always closes the active overlay
            if keyCode == Key.Named.escape.rawValue {
                hideActive()
                return true
            }

            // Only intercept keys that the overlay will actually handle
            // Let all other keys (including system shortcuts) pass through
            switch overlay {
            case .hint(let window):
                // Hint overlay only handles: hint characters (unmodified) and delete/backspace
                let hasModifiers = event.flags.contains(.maskCommand)
                    || event.flags.contains(.maskControl)
                    || event.flags.contains(.maskAlternate)

                if hasModifiers {
                    return false  // Let system handle modified keys
                }

                // Check if it's delete/backspace
                let isDelete =
                    keyCode == Key.Named.delete.rawValue
                    || keyCode == Key.Named.forwardDelete.rawValue

                // Check if it's a hint character
                var isHintChar = false
                if let nsEvent = NSEvent(cgEvent: event),
                    let chars = nsEvent.characters?.lowercased(),
                    let firstChar = chars.first
                {
                    isHintChar = HintManager.hintCharactersSet.contains(firstChar)
                }

                if isDelete || isHintChar {
                    if let nsEvent = NSEvent(cgEvent: event) {
                        window.sendEvent(nsEvent)
                        return true
                    }
                }
                return false  // Let unhandled keys pass through

            case .keybindingAssignment(let window):
                // Keybinding assignment only handles: unmodified letters and numbers
                let hasModifiers = event.flags.contains(.maskCommand)
                    || event.flags.contains(.maskControl)
                    || event.flags.contains(.maskAlternate)

                if hasModifiers {
                    return false  // Let system handle modified keys
                }

                // Check if it's a letter or number
                if let nsEvent = NSEvent(cgEvent: event),
                    let chars = nsEvent.characters,
                    let firstChar = chars.first,
                    firstChar.isLetter || firstChar.isNumber
                {
                    window.sendEvent(nsEvent)
                    return true
                }
                return false  // Let unhandled keys pass through

            case .windowSwitcher:
                // Window switcher doesn't handle keyboard input
                return false
            }
        }

        return false
    }

    // MARK: - Private Helpers

    private func showHintLoading() {
        let contentView = LoadingOverlayView(onDismiss: { [weak self] in
            self?.hideActive()
        })
        let hostingView = NSHostingView(rootView: contentView)

        let mouseLocation = NSEvent.mouseLocation
        let targetScreen =
            NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main

        guard let screen = targetScreen else { return }

        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        window.contentView = hostingView
        window.backgroundColor = .clear
        window.isOpaque = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = false
        window.orderFrontRegardless()

        activeOverlay = .hint(window: window)
    }

    private func updateHintOverlayWithElements(_ elements: [ClickableElement], target: AXInterface.HintTarget) {
        guard case .hint(let window) = activeOverlay else { return }

        let manager = HintManager(elements: elements)

        let contentView = HintOverlayView(
            elements: elements,
            windowFrame: window.frame,
            hintManager: manager,
            onElementClick: { [weak self] element in
                self?.clickElement(element, in: target)
            },
            onDismiss: { [weak self] in
                self?.hideActive()
            }
        )
        let hostingView = NSHostingView(rootView: contentView)

        window.contentView = hostingView
        // Keep the same window, just update content
    }

    private func clickElement(_ element: ClickableElement, in target: AXInterface.HintTarget) {
        _ = AXInterface.clickElement(element, in: target)
        hideActive()
    }

    private func showOverlayWindow<Content: View>(with content: Content, type: OverlayType) {
        let hostingView = NSHostingView(rootView: content)

        // Get the screen containing the mouse cursor
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen =
            NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main

        guard let screen = targetScreen else { return }
        let screenFrame = screen.frame

        let window = NSWindow(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window.contentView = hostingView
        window.backgroundColor = .clear
        window.isOpaque = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = false
        window.orderFrontRegardless()

        switch type {
        case .keybindingAssignment:
            activeOverlay = .keybindingAssignment(window: window)
        }
    }

    private enum OverlayType {
        case keybindingAssignment
    }
}
