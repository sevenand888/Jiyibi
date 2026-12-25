// Build 30 : deterministic unit tests for the unified voice state machine:
// - Dedicated mic button: tap-to-toggle continuous hands-free recording (tap to start, tap to finish,
//   cancel pill available, no conflict with input-overlay hold-to-speak)
// - Input overlay: hold-to-record, slide-up-to-lock, slide-left-to-cancel (unchanged from build 27)
import CoreGraphics
import Foundation
import Testing
@testable import Bookkeeping

struct VoiceHoldStateMachineTests {
    private let config = VoiceHoldConfig()

    @Test func defaultConfigMatchesSpecThresholds() {
        #expect(config.micButtonHoldDelay == 0.0)
        #expect(config.inputOverlayHoldDelay == 0.10)
        #expect(config.minValidDuration == 0.30)
        #expect(config.lockUpThreshold >= 60 && config.lockUpThreshold <= 80)
        #expect(config.cancelLeftThreshold >= 50 && config.cancelLeftThreshold <= 60)
        #expect(config.cancelRecoveryThreshold < config.cancelLeftThreshold)
        #expect(DiaryRecorder.minDurationSec == 0.30)
    }

    @Test func micButtonTapStartsHandsFreeContinuousRecordingAndTapAgainEndsOrDiscardsShort() {
        var sm = VoiceHoldStateMachine(config: config)
        // First tap immediately enters hands-free `.locked` mode with `isLockedViaMicToggle == true`.
        let firstTap = sm.handle(.micButtonTapped(at: 10.0))
        #expect(firstTap == .beginRecording(haptic: .medium))
        #expect(sm.state == .locked)
        #expect(sm.state.isHandsFree)
        #expect(sm.state.isRecordingUIActive)
        #expect(sm.isLockedViaMicToggle)
        #expect(sm.activeEntry == .micButton)
        #expect(!sm.isFingerDown)

        // Accidental quick second tap (< 0.30s) discards safely instead of sending empty audio.
        let quickStop = sm.handle(.micButtonTapped(at: 10.20))
        #expect(quickStop == .discardTooShort(haptic: .warning))
        #expect(sm.state == .idle)
        #expect(!sm.isLockedViaMicToggle)

        // Valid duration tap-to-stop sends through existing ASR -> confirm pipeline.
        #expect(sm.handle(.micButtonTapped(at: 20.0)) == .beginRecording(haptic: .medium))
        #expect(sm.state == .locked)
        #expect(sm.handle(.micButtonTapped(at: 21.5)) == .stopAndSend)
        #expect(sm.state == .idle)
        #expect(!sm.isLockedViaMicToggle)

        // Cancel button discards hands-free mic-toggle recording.
        #expect(sm.handle(.micButtonTapped(at: 30.0)) == .beginRecording(haptic: .medium))
        #expect(sm.handle(.cancelTapped) == .cancelAndDiscard)
        #expect(sm.state == .idle)
        #expect(!sm.isLockedViaMicToggle)
    }

    @Test func micButtonNeverEntersHoldModeAndDoesNotConflictWithInputOverlayHold() {
        var sm = VoiceHoldStateMachine(config: config)
        // Hold-style pressDown on micButton is ignored so mic button stays strictly tap-to-toggle.
        #expect(sm.handle(.pressDown(entry: .micButton, at: 1.0)) == .none)
        #expect(sm.state == .idle)

        // When input overlay is actively holding/recording, mic tap does not disrupt it.
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 2.0)) == .none)
        #expect(sm.state == .pressing)
        #expect(sm.handle(.micButtonTapped(at: 2.04)) == .none)
        #expect(sm.state == .pressing)
        #expect(sm.handle(.holdDelayElapsed(at: 2.10)) == .beginRecording(haptic: .medium))
        #expect(sm.state == .recording)
        #expect(!sm.isLockedViaMicToggle)
        #expect(sm.handle(.micButtonTapped(at: 2.50)) == .none)
        #expect(sm.state == .recording)
        #expect(sm.handle(.pressEnded(at: 2.80)) == .stopAndSend)
        #expect(sm.state == .idle)
    }

    @Test func micTogglePausedByInterruptionPreservesToggleModeForSendOrCancel() {
        var sm = VoiceHoldStateMachine(config: config)
        #expect(sm.handle(.micButtonTapped(at: 1.0)) == .beginRecording(haptic: .medium))
        #expect(sm.isLockedViaMicToggle)
        #expect(sm.handle(.interrupted) == .pauseAndRetainClip)
        #expect(sm.state == .lockedPaused)
        #expect(sm.isLockedViaMicToggle)

        // Tapping stop/send submits the retained clip cleanly.
        #expect(sm.handle(.micButtonTapped(at: 5.0)) == .submitRetainedClip)
        #expect(sm.state == .idle)
        #expect(!sm.isLockedViaMicToggle)
    }

    @Test func inputOverlayTapFocusesKeyboardAndHoldActivatesRecording() {
        var sm = VoiceHoldStateMachine(config: config)
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 2.0)) == .none)
        #expect(sm.state == .pressing)
        #expect(!sm.state.isRecordingUIActive)

        // Quick tap before 0.10s opens the keyboard cleanly.
        #expect(sm.handle(.pressEnded(at: 2.07)) == .tapToFocusInput)
        #expect(sm.state == .idle)

        // Hold past 0.10s transitions into recording with medium haptic.
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 3.0)) == .none)
        #expect(sm.handle(.holdDelayElapsed(at: 3.10)) == .beginRecording(haptic: .medium))
        #expect(sm.state == .recording)
        #expect(!sm.isLockedViaMicToggle)

        // Too-short release after activation discards with warning.
        #expect(sm.handle(.pressEnded(at: 3.28)) == .discardTooShort(haptic: .warning))
        #expect(sm.state == .idle)

        // Longer hold sends normally.
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 4.0)) == .none)
        #expect(sm.handle(.holdDelayElapsed(at: 4.10)) == .beginRecording(haptic: .medium))
        #expect(sm.handle(.pressEnded(at: 5.0)) == .stopAndSend)
        #expect(sm.state == .idle)
    }

    @Test func inputOverlayFastUpwardDragPromotesImmediatelyAndDownwardDragAborts() {
        var sm = VoiceHoldStateMachine(config: config)
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        // Downward drag > abort distance cancels silently without focusing keyboard.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: 0, height: 24), at: 1.04)) == .cancelPendingPress)
        #expect(sm.state == .idle)

        // Fast upward drag immediately promotes from pressing to recording.
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 2.0)) == .none)
        #expect(sm.handle(.dragChanged(translation: CGSize(width: 0, height: -20), at: 2.03)) == .beginRecording(haptic: .medium))
        #expect(sm.state == .recording)
        // Continuing past lock threshold locks hands-free (via slide-up, not mic toggle).
        #expect(sm.handle(.dragChanged(translation: CGSize(width: 0, height: -72), at: 2.15)) == .enterLocked(haptic: .rigid))
        #expect(sm.state == .locked)
        #expect(!sm.isLockedViaMicToggle)
    }

    @Test func slideUpLocksHandsFreeAndSupportsSendOrCancelAfterFingerLift() {
        var sm = VoiceHoldStateMachine(config: config)
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        #expect(sm.handle(.holdDelayElapsed(at: 1.10)) == .beginRecording(haptic: .medium))

        // Below lock threshold remains in recording.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -4, height: -50), at: 1.2)) == .none)
        #expect(sm.state == .recording)

        // Crossing lock threshold snaps into locked.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -5, height: -70), at: 1.3)) == .enterLocked(haptic: .rigid))
        #expect(sm.state == .locked)
        #expect(sm.state.isHandsFree)
        #expect(!sm.isLockedViaMicToggle)

        // Finger lift keeps recording running hands-free.
        #expect(sm.handle(.pressEnded(at: 1.4)) == .none)
        #expect(sm.state == .locked)
        #expect(!sm.isFingerDown)

        // Dragging back down or left while locked does NOT cancel or unlock.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -90, height: 40), at: 1.5)) == .none)
        #expect(sm.state == .locked)

        // Tapping Send stops and sends.
        #expect(sm.handle(.sendTapped(at: 2.5)) == .stopAndSend)
        #expect(sm.state == .idle)

        // Tapping Cancel discards.
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 3.0)) == .none)
        #expect(sm.handle(.holdDelayElapsed(at: 3.10)) == .beginRecording(haptic: .medium))
        #expect(sm.handle(.dragChanged(translation: CGSize(width: 0, height: -75), at: 3.2)) == .enterLocked(haptic: .rigid))
        #expect(sm.handle(.pressEnded(at: 3.3)) == .none)
        #expect(sm.handle(.cancelTapped) == .cancelAndDiscard)
        #expect(sm.state == .idle)
    }

    @Test func slideLeftEntersWillCancelRecoversWithHysteresisAndDiscardsOnRelease() {
        var sm = VoiceHoldStateMachine(config: config)
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        #expect(sm.handle(.holdDelayElapsed(at: 1.10)) == .beginRecording(haptic: .medium))

        // Below cancel threshold stays recording.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -40, height: -2), at: 1.2)) == .none)
        #expect(sm.state == .recording)

        // Past cancel threshold enters willCancel.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -56, height: -2), at: 1.3)) == .enterWillCancel(haptic: .light))
        #expect(sm.state == .willCancel)

        // Hysteresis band (-56 < x <= -40) stays in willCancel to prevent flicker.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -45, height: -2), at: 1.35)) == .none)
        #expect(sm.state == .willCancel)

        // Sliding back past recovery threshold restores recording.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -35, height: -2), at: 1.4)) == .exitWillCancel)
        #expect(sm.state == .recording)

        // Sliding left again and releasing discards.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -70, height: 0), at: 1.5)) == .enterWillCancel(haptic: .light))
        #expect(sm.handle(.pressEnded(at: 1.8)) == .cancelAndDiscard)
        #expect(sm.state == .idle)
    }

    @Test func interruptionDiscardsHoldStatesAndPausesLockedStateForReview() {
        // Hold recording -> discarded immediately on interruption.
        var holdSM = VoiceHoldStateMachine(config: config)
        #expect(holdSM.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        #expect(holdSM.handle(.holdDelayElapsed(at: 1.10)) == .beginRecording(haptic: .medium))
        #expect(holdSM.handle(.interrupted) == .cancelInterrupted)
        #expect(holdSM.state == .idle)

        // WillCancel -> discarded immediately on interruption.
        var cancelSM = VoiceHoldStateMachine(config: config)
        #expect(cancelSM.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        #expect(cancelSM.handle(.holdDelayElapsed(at: 1.10)) == .beginRecording(haptic: .medium))
        #expect(cancelSM.handle(.dragChanged(translation: CGSize(width: -65, height: 0), at: 1.2)) == .enterWillCancel(haptic: .light))
        #expect(cancelSM.handle(.interrupted) == .cancelInterrupted)
        #expect(cancelSM.state == .idle)

        // Locked hands-free -> stops and retains clip for Send/Cancel.
        var lockedSM = VoiceHoldStateMachine(config: config)
        #expect(lockedSM.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        #expect(lockedSM.handle(.holdDelayElapsed(at: 1.10)) == .beginRecording(haptic: .medium))
        #expect(lockedSM.handle(.dragChanged(translation: CGSize(width: 0, height: -80), at: 1.3)) == .enterLocked(haptic: .rigid))
        #expect(lockedSM.handle(.interrupted) == .pauseAndRetainClip)
        #expect(lockedSM.state == .lockedPaused)
        #expect(lockedSM.state.isHandsFree)
        #expect(lockedSM.state.isRecordingUIActive)

        // Repeated interruptions stay in lockedPaused without dropping the clip.
        #expect(lockedSM.handle(.interrupted) == .none)
        #expect(lockedSM.state == .lockedPaused)

        // User can send retained clip.
        #expect(lockedSM.handle(.sendTapped(at: 9.0)) == .submitRetainedClip)
        #expect(lockedSM.state == .idle)

        // Or cancel retained clip.
        #expect(lockedSM.handle(.pressDown(entry: .inputOverlay, at: 10.0)) == .none)
        #expect(lockedSM.handle(.holdDelayElapsed(at: 10.10)) == .beginRecording(haptic: .medium))
        #expect(lockedSM.handle(.dragChanged(translation: CGSize(width: 0, height: -80), at: 10.2)) == .enterLocked(haptic: .rigid))
        #expect(lockedSM.handle(.interrupted) == .pauseAndRetainClip)
        #expect(lockedSM.handle(.cancelTapped) == .cancelAndDiscard)
        #expect(lockedSM.state == .idle)
    }

    @Test func maxDurationStartFailureAndProgressCalculation() {
        var sm = VoiceHoldStateMachine(config: config)
        #expect(sm.lockProgress(for: CGSize(width: 0, height: -35)) == 0)
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        #expect(sm.handle(.holdDelayElapsed(at: 1.10)) == .beginRecording(haptic: .medium))
        #expect(sm.lockProgress(for: CGSize(width: 0, height: -35)) == 0.5)
        #expect(sm.lockProgress(for: CGSize(width: 0, height: -140)) == 1.0)
        #expect(sm.cancelProgress(for: CGSize(width: -28, height: 0)) == 0.5)
        #expect(sm.cancelProgress(for: CGSize(width: -120, height: 0)) == 1.0)

        #expect(sm.handle(.maxDurationReached) == .submitMaxDurationClip)
        #expect(sm.state == .idle)

        #expect(sm.handle(.micButtonTapped(at: 2.0)) == .beginRecording(haptic: .medium))
        #expect(sm.handle(.startFailed) == .handleStartError)
        #expect(sm.state == .idle)
        #expect(!sm.isLockedViaMicToggle)

        // Locked state also respects maxDurationReached.
        #expect(sm.handle(.micButtonTapped(at: 3.0)) == .beginRecording(haptic: .medium))
        #expect(sm.handle(.maxDurationReached) == .submitMaxDurationClip)
        #expect(sm.state == .idle)
    }

    @Test func diagonalEscapeFromWillCancelToLockWorksOnlyWhenStronglyUpward() {
        var sm = VoiceHoldStateMachine(config: config)
        #expect(sm.handle(.pressDown(entry: .inputOverlay, at: 1.0)) == .none)
        #expect(sm.handle(.holdDelayElapsed(at: 1.10)) == .beginRecording(haptic: .medium))
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -60, height: 0), at: 1.2)) == .enterWillCancel(haptic: .light))
        // Strongly upward while still slightly left snaps into locked.
        #expect(sm.handle(.dragChanged(translation: CGSize(width: -48, height: -85), at: 1.4)) == .enterLocked(haptic: .rigid))
        #expect(sm.state == .locked)
        #expect(!sm.isLockedViaMicToggle)
    }
}
