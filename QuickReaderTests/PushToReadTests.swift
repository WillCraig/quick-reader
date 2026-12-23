import Foundation
import Testing
@testable import QuickReader

@Suite("Push-to-Read keyboard state machine")
struct PushToReadTests {
    private struct Harness {
        var controller = PushToReadController()
        var isPlaying = false

        mutating func send(
            _ phase: PushToReadPhase,
            modeEnabled: Bool = true,
            activeInCurrentMode: Bool = true
        ) -> PushToReadAction {
            let action = controller.handle(
                phase,
                modeEnabled: modeEnabled,
                activeInCurrentMode: activeInCurrentMode,
                isPlaying: isPlaying
            )
            switch action {
            case .startPlayback: isPlaying = true
            case .stopPlayback: isPlaying = false
            case .togglePlayback: isPlaying.toggle()
            case .none: break
            }
            return action
        }
    }

    @Test("Off keeps Space as a press-only toggle; release and repeat do nothing")
    func standardModeTogglesOnPressOnly() {
        var harness = Harness()
        #expect(harness.send(.down, modeEnabled: false) == .togglePlayback)
        #expect(harness.isPlaying)
        #expect(harness.send(.repeated, modeEnabled: false) == .none)
        #expect(harness.isPlaying)
        #expect(harness.send(.up, modeEnabled: false) == .none)
        #expect(harness.isPlaying)
        #expect(harness.send(.down, modeEnabled: false) == .togglePlayback)
        #expect(!harness.isPlaying)
    }

    @Test("Hold starts playback immediately, auto-repeat is ignored, release pauses")
    func holdStartsAndReleasePauses() {
        var harness = Harness()
        #expect(harness.send(.down) == .startPlayback)
        #expect(harness.isPlaying)
        #expect(harness.controller.isHolding)
        #expect(harness.send(.repeated) == .none)
        #expect(harness.isPlaying)
        #expect(harness.send(.repeated) == .none)
        #expect(harness.send(.up) == .stopPlayback)
        #expect(!harness.isPlaying)
        #expect(!harness.controller.isHolding)
        #expect(harness.send(.up) == .none)
        #expect(!harness.isPlaying)
    }

    @Test("Holding from a hands-free play leaves it running; release pauses it")
    func holdWhileAlreadyPlayingPausesOnRelease() {
        var harness = Harness()
        harness.isPlaying = true
        #expect(harness.send(.down) == .none)
        #expect(harness.isPlaying)
        #expect(harness.controller.isHolding)
        #expect(harness.send(.up) == .stopPlayback)
        #expect(!harness.isPlaying)
    }

    @Test("Re-holding after pause starts again (resume ramp happens in ReaderView)")
    func reholdRestarts() {
        var harness = Harness()
        #expect(harness.send(.down) == .startPlayback)
        #expect(harness.send(.up) == .stopPlayback)
        #expect(harness.send(.down) == .startPlayback)
        #expect(harness.isPlaying)
        #expect(harness.send(.up) == .stopPlayback)
    }

    @Test("Outside RSVP, Space keeps the normal toggle mapping and never holds")
    func inactiveModeFallsBackToToggle() {
        var harness = Harness()
        #expect(harness.send(.down, activeInCurrentMode: false) == .togglePlayback)
        #expect(harness.isPlaying)
        #expect(!harness.controller.isHolding)
        #expect(harness.send(.repeated, activeInCurrentMode: false) == .none)
        #expect(harness.send(.up, activeInCurrentMode: false) == .none)
        #expect(harness.isPlaying)
    }

    @Test("Reset after an interruption makes a late key-up harmless")
    func resetDropsLateRelease() {
        var harness = Harness()
        #expect(harness.send(.down) == .startPlayback)
        #expect(harness.controller.isHolding)
        harness.controller.reset()
        harness.isPlaying = false // interruption paused playback
        #expect(!harness.controller.isHolding)
        #expect(harness.send(.up) == .none)
        // A fresh press after the interruption still works.
        #expect(harness.send(.down) == .startPlayback)
        #expect(harness.send(.up) == .stopPlayback)
    }

    @Test("Releasing after playback ended on its own clears the hold without stopping")
    func releaseAfterNaturalEnd() {
        var harness = Harness()
        #expect(harness.send(.down) == .startPlayback)
        harness.isPlaying = false // reached end of book while key was down
        #expect(harness.send(.up) == .none)
        #expect(!harness.controller.isHolding)
        #expect(!harness.isPlaying)
    }

    @Test("A stray key-up without a press does nothing")
    func strayReleaseIgnored() {
        var harness = Harness()
        harness.isPlaying = true
        #expect(harness.send(.up) == .none)
        #expect(harness.isPlaying)
    }

    @Test("Auto-repeat never starts or stops playback on its own")
    func repeatIsInert() {
        var harness = Harness()
        #expect(harness.send(.repeated) == .none)
        #expect(!harness.isPlaying)
        harness.isPlaying = true
        #expect(harness.send(.repeated) == .none)
        #expect(harness.isPlaying)
    }

    @Test("AppStorage key is stable and off by default")
    func settingDefaults() {
        #expect(PushToReadSetting.key == "pushToRead")
        #expect(PushToReadSetting.defaultEnabled == false)
    }
}
