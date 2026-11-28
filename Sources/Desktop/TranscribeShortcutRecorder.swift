import AppKit
import Core
import SwiftUI

final class TranscribeShortcutRecorder: ObservableObject {
  @Published private(set) var isRecording = false

  private var monitor: Any?
  private var fnIsDown = false
  private var fnWasPressedAlone = false
  private var candidate: TranscribeShortcut?

  func start(onRecord: @escaping (TranscribeShortcut) -> Void) {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) {
      [weak self] event in
      guard let self else { return event }
      return self.handle(event, onRecord: onRecord)
    }
    guard monitor != nil else { return }
    DictationController.shared.isEditingTranscribeShortcut = true
    isRecording = true
  }

  func stop() {
    guard let monitor else { return }
    NSEvent.removeMonitor(monitor)
    self.monitor = nil
    candidate = nil
    fnIsDown = false
    fnWasPressedAlone = false
    DictationController.shared.isEditingTranscribeShortcut = false
    isRecording = false
  }

  private func handle(_ event: NSEvent, onRecord: (TranscribeShortcut) -> Void) -> NSEvent? {
    switch event.type {
    case .flagsChanged:
      if TranscribeShortcut.isFnKey(event.keyCode) {
        fnIsDown = event.modifierFlags.contains(.function)
        if fnIsDown {
          let otherModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
          fnWasPressedAlone = event.modifierFlags.intersection(otherModifiers).isEmpty
        } else if fnWasPressedAlone && candidate == nil {
          stop()
          onRecord(.fn)
        }
      } else {
        fnWasPressedAlone = false
      }
      return event
    case .keyDown:
      guard !event.isARepeat, !TranscribeShortcut.isFnKey(event.keyCode) else { return nil }
      if event.keyCode == UInt16(Key.Named.escape.rawValue) {
        stop()
        return nil
      }
      fnWasPressedAlone = false
      if candidate == nil {
        var flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        if fnIsDown { flags.insert(.maskSecondaryFn) } else { flags.remove(.maskSecondaryFn) }
        candidate = TranscribeShortcut(keyCode: event.keyCode, flags: flags, keyName: keyName(for: event))
      }
      return nil
    case .keyUp:
      if let candidate, event.keyCode == candidate.keyCode {
        stop()
        onRecord(candidate)
      }
      return nil
    default:
      return event
    }
  }

  private func keyName(for event: NSEvent) -> String {
    switch Key.Named(rawValue: Int64(event.keyCode)) {
    case .space: return "Space"
    case .return: return "Return"
    case .tab: return "Tab"
    case .delete: return "Delete"
    case .forwardDelete: return "Forward Delete"
    case .leftArrow: return "Left Arrow"
    case .rightArrow: return "Right Arrow"
    case .upArrow: return "Up Arrow"
    case .downArrow: return "Down Arrow"
    case .home: return "Home"
    case .end: return "End"
    case .pageUp: return "Page Up"
    case .pageDown: return "Page Down"
    default: break
    }

    if let typed = event.characters(byApplyingModifiers: []), let first = typed.unicodeScalars.first {
      if (NSF1FunctionKey...NSF35FunctionKey).contains(Int(first.value)) {
        return "F\(Int(first.value) - NSF1FunctionKey + 1)"
      }
      if first.properties.generalCategory != .privateUse, !CharacterSet.controlCharacters.contains(first) {
        return typed.uppercased()
      }
    }
    return "Key \(event.keyCode)"
  }
}
