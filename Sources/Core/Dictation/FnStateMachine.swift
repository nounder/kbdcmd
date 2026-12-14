import Foundation

// Pure FN-key dictation state machine: consumes timestamped events, returns
// effects for the caller to execute. No clocks, timers, or IO — fully
// deterministic and unit-testable.
public struct FnStateMachine {
  public struct Config {
    // Delay before the hold cue and overlay while fn is held. Audio capture
    // itself starts at fn-down, so this only gates feedback: short enough to
    // feel immediate, long enough that taps and fn-combos don't flash/beep.
    public var holdIndicatorDelay: TimeInterval = 0.15
    // A press released before this counts as a tap even if the hold overlay
    // already appeared; only longer presses transcribe on release.
    public var tapMaxDuration: TimeInterval = 0.60
    // Max gap between first-tap release and second press.
    public var doubleTapWindow: TimeInterval = 0.75
    // Minimum toggle-session age before fn ends it (debounces the double-tap).
    public var minToggleDuration: TimeInterval = 0.60
    public var maxSessionDuration: TimeInterval = 300
    public var holdEnabled = true
    public var doubleTapEnabled = true
    public var shortcutBehavior: DictationSettings.ShortcutBehavior = .auto
    public var cancelKeyCode: Int64 = 53

    var hasEnabledGesture: Bool {
      switch shortcutBehavior {
      case .auto: return holdEnabled || doubleTapEnabled
      case .hold: return holdEnabled
      case .toggle: return true
      }
    }

    public init() {}
  }

  public enum State: Equatable {
    case idle
    case awaitingModelSetup
    case pending(downAt: TimeInterval)
    case awaitingSecondTap(cuePlayed: Bool)
    case holdRecording(downAt: TimeInterval)
    case toggleActive(startedAt: TimeInterval)
    case transcribing
  }

  public enum Event: Equatable {
    case fnDown
    case fnUp
    case holdTimerFired
    case tapTimerFired
    case maxSessionTimerFired
    case keyDown(keyCode: Int64)
    case otherModifierChanged
    case sessionCompleted
  }

  public enum Effect: Equatable {
    case startCapture
    case showModelUnavailable
    case showRecordingTimedOut
    case discardCapture
    case playStartCue
    case showHoldOverlay
    case showToggleOverlay
    case hideOverlay
    case armHoldTimer(TimeInterval)
    case cancelHoldTimer
    case armTapTimer(TimeInterval)
    case cancelTapTimer
    case armMaxSessionTimer(TimeInterval)
    case cancelMaxSessionTimer
    case beginToggleSession
    case finishHoldSession
    case finishToggleSession
    case cancelToggleSession
  }

  public struct Output: Equatable {
    public let effects: [Effect]
    public let consumeEvent: Bool

    static func passThrough(_ effects: [Effect] = []) -> Output {
      Output(effects: effects, consumeEvent: false)
    }

    static func consume(_ effects: [Effect] = []) -> Output {
      Output(effects: effects, consumeEvent: true)
    }
  }

  public var config: Config
  public private(set) var state: State = .idle
  private var ignoreNextFnUp = false

  public init(config: Config = Config()) {
    self.config = config
  }

  public var isEngaged: Bool {
    switch state {
    case .idle, .transcribing: return false
    default: return true
    }
  }

  // A quick fn tap also emits a regular keyDown/keyUp for the Globe key
  // itself (keycode 179; 63 on some keyboards). Those must not count as
  // "fn + other key" combos or they abort the double-tap state.
  private static let globeKeyCodes: Set<Int64> = [179, 63]

  public mutating func handle(
    _ event: Event, at now: TimeInterval, modelAvailable: Bool = true
  ) -> Output {
    if case .keyDown(let keyCode) = event, Self.globeKeyCodes.contains(keyCode) {
      return .passThrough()
    }
    if event == .fnUp && ignoreNextFnUp {
      ignoreNextFnUp = false
      return .consume()
    }
    if event == .maxSessionTimerFired {
      switch state {
      case .pending, .holdRecording, .awaitingSecondTap:
        return .passThrough(discardRecording() + [.showRecordingTimedOut])
      default:
        break
      }
    }

    switch state {
    case .idle:
      return handleIdle(event, at: now, modelAvailable: modelAvailable)
    case .awaitingModelSetup:
      switch event {
      case .fnUp:
        state = .idle
        return .passThrough([.showModelUnavailable])
      case .keyDown, .otherModifierChanged:
        state = .idle
        return .passThrough()
      default:
        return .passThrough()
      }
    case .pending(let downAt):
      return handlePending(event, at: now, downAt: downAt)
    case .awaitingSecondTap(let cuePlayed):
      return handleAwaitingSecondTap(event, at: now, cuePlayed: cuePlayed)
    case .holdRecording(let downAt):
      return handleHoldRecording(event, at: now, downAt: downAt)
    case .toggleActive(let startedAt):
      return handleToggleActive(event, at: now, startedAt: startedAt)
    case .transcribing:
      return handleTranscribing(event)
    }
  }

  // The mic starts listening silently the moment fn goes down so hold
  // dictation never loses the first word. The audible start cue is decoupled
  // from capture and plays exactly once per gesture, when a mode actually
  // engages — at the hold indicator, or at the second tap of a double-tap
  // (unless a slow first press already played it).
  private mutating func handleIdle(
    _ event: Event, at now: TimeInterval, modelAvailable: Bool
  ) -> Output {
    guard event == .fnDown, config.hasEnabledGesture else { return .passThrough() }
    guard modelAvailable else {
      // Wait for release to distinguish a standalone Fn press from a combo.
      state = .awaitingModelSetup
      return .passThrough()
    }
    state = .pending(downAt: now)
    return .passThrough([
      .startCapture, .armHoldTimer(config.holdIndicatorDelay),
      .armMaxSessionTimer(config.maxSessionDuration),
    ])
  }

  private mutating func handlePending(
    _ event: Event, at now: TimeInterval, downAt: TimeInterval
  ) -> Output {
    switch event {
    case .holdTimerFired:
      state = .holdRecording(downAt: downAt)
      return .passThrough(config.shortcutBehavior != .toggle && config.holdEnabled
        ? [.playStartCue, .showHoldOverlay] : [])
    case .fnUp:
      // The indicator timer can run late on a busy Mac. Classify the actual hold.
      if config.shortcutBehavior != .toggle && now - downAt >= config.tapMaxDuration {
        guard config.holdEnabled else { return .passThrough(discardRecording()) }
        state = .transcribing
        return .consume([.cancelHoldTimer, .cancelMaxSessionTimer, .finishHoldSession])
      }
      return registerTap(cuePlayed: false, at: now)
    case .keyDown(let keyCode) where keyCode == config.cancelKeyCode:
      return .consume(discardRecording())
    case .keyDown, .otherModifierChanged:
      return .passThrough(discardRecording())
    default:
      return .passThrough()
    }
  }

  private mutating func handleAwaitingSecondTap(
    _ event: Event, at now: TimeInterval, cuePlayed: Bool
  ) -> Output {
    switch event {
    case .fnDown:
      guard config.doubleTapEnabled else {
        return .passThrough(discardRecording())
      }
      state = .toggleActive(startedAt: now)
      ignoreNextFnUp = true
      var effects: [Effect] = [.cancelTapTimer]
      if !cuePlayed {
        effects.append(.playStartCue)
      }
      effects.append(contentsOf: [
        .showToggleOverlay,
        .beginToggleSession,
        .armMaxSessionTimer(config.maxSessionDuration),
      ])
      return .consume(effects)
    case .tapTimerFired, .keyDown, .otherModifierChanged:
      return .passThrough(discardRecording())
    default:
      return .passThrough()
    }
  }

  private mutating func handleHoldRecording(
    _ event: Event, at now: TimeInterval, downAt: TimeInterval
  ) -> Output {
    switch event {
    case .fnUp:
      if config.shortcutBehavior == .toggle || now - downAt < config.tapMaxDuration {
        let output = registerTap(cuePlayed: config.holdEnabled, at: now)
        return Output(effects: [.hideOverlay] + output.effects, consumeEvent: output.consumeEvent)
      }
      guard config.shortcutBehavior != .toggle && config.holdEnabled else {
        return .passThrough(discardRecording() + [.hideOverlay])
      }
      state = .transcribing
      return .consume([.cancelMaxSessionTimer, .finishHoldSession])
    case .keyDown(let keyCode) where keyCode == config.cancelKeyCode:
      return .consume(discardRecording() + [.hideOverlay])
    case .keyDown, .otherModifierChanged:
      return .passThrough(discardRecording() + [.hideOverlay])
    default:
      return .passThrough()
    }
  }

  private mutating func handleToggleActive(
    _ event: Event, at now: TimeInterval, startedAt: TimeInterval
  ) -> Output {
    switch event {
    case .fnDown:
      guard now - startedAt >= config.minToggleDuration else {
        ignoreNextFnUp = true
        return .consume()
      }
      state = .transcribing
      ignoreNextFnUp = true
      return .consume([.cancelMaxSessionTimer, .finishToggleSession])
    case .keyDown(let keyCode) where keyCode == config.cancelKeyCode:
      state = .idle
      return .consume([.cancelMaxSessionTimer, .cancelToggleSession])
    case .maxSessionTimerFired:
      state = .transcribing
      return .passThrough([.finishToggleSession])
    default:
      return .passThrough()
    }
  }

  private mutating func handleTranscribing(_ event: Event) -> Output {
    if event == .sessionCompleted {
      state = .idle
    }
    return .passThrough()
  }

  private mutating func discardRecording() -> [Effect] {
    state = .idle
    return [.cancelHoldTimer, .cancelTapTimer, .cancelMaxSessionTimer, .discardCapture]
  }

  // The mic keeps running through awaitingSecondTap so a toggle session
  // reuses it instead of re-activating the microphone; cuePlayed records
  // whether a slow first press already played the start cue.
  private mutating func registerTap(cuePlayed: Bool, at now: TimeInterval) -> Output {
    if config.shortcutBehavior == .toggle {
      state = .toggleActive(startedAt: now)
      ignoreNextFnUp = false
      return .consume([.cancelHoldTimer, .playStartCue, .showToggleOverlay,
        .beginToggleSession, .armMaxSessionTimer(config.maxSessionDuration)])
    }
    guard config.shortcutBehavior != .hold, config.doubleTapEnabled else {
      return .passThrough(discardRecording())
    }
    state = .awaitingSecondTap(cuePlayed: cuePlayed)
    return .passThrough([.cancelHoldTimer, .armTapTimer(config.doubleTapWindow)])
  }
}
