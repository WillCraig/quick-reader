import Foundation

// Push-to-Read (external keyboard): hold Space in the RSVP strip and words
// advance while the key is down; release and playback pauses immediately so
// you can look away without losing your place. Pure state machine so the
// hold/repeat/release semantics are unit-testable without a keyboard.

public enum PushToReadSetting {
    public static let key = "pushToRead"
    public static let defaultEnabled = false
}

public enum PushToReadPhase: Equatable, Sendable {
    case down
    case repeated
    case up
}

public enum PushToReadAction: Equatable, Sendable {
    case none
    case startPlayback
    case stopPlayback
    case togglePlayback
}

/// Tracks whether Space is currently held for Push-to-Read. `handle` maps a
/// hardware key phase to a playback action for ReaderView to apply.
///
/// Semantics:
/// - Off (or outside the RSVP strip): Space keeps the standard mapping —
///   toggle on the initial press; auto-repeat and key-up do nothing.
/// - On, inside the RSVP strip:
///   - press: start playback if paused; if already playing, leave it running
///   - auto-repeat: ignored (the word cadence drives the motion)
///   - release: pause playback if this press was holding it
///   - `reset()` on interruptions (background, resize, peek, mode change) so
///     a missed key-up can never pause a later session.
public struct PushToReadController: Equatable, Sendable {
    public private(set) var isHolding = false

    public init() {}

    public mutating func handle(
        _ phase: PushToReadPhase,
        modeEnabled: Bool,
        activeInCurrentMode: Bool,
        isPlaying: Bool
    ) -> PushToReadAction {
        guard modeEnabled, activeInCurrentMode else {
            // Standard Space mapping: toggle on the initial press only.
            return phase == .down ? .togglePlayback : .none
        }
        switch phase {
        case .down:
            isHolding = true
            return isPlaying ? .none : .startPlayback
        case .repeated:
            return .none
        case .up:
            guard isHolding else { return .none }
            isHolding = false
            return isPlaying ? .stopPlayback : .none
        }
    }

    public mutating func reset() {
        isHolding = false
    }
}
