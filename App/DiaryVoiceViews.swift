import SwiftUI
import UIKit
import PhotosUI
import AVFoundation
import Combine

// MARK: - Unified Hold-to-Record State Machine (Telegram / WhatsApp Pattern)

/// Interaction state shared by every voice entry (mic buttons and hold-to-speak input overlays).
enum VoiceHoldState: Equatable, Sendable {
    case idle
    /// Only used by `inputOverlay` during its brief tap-vs-hold disambiguation window.
    case pressing
    /// Finger held down, recording UI immediately visible while audio hardware warms up / records.
    case recording
    /// Finger held down and slid left past cancel threshold; release discards.
    case willCancel
    /// Finger slid up past lock threshold; hands-free recording continues after lifting finger.
    case locked
    /// Locked recording paused by call/background/interruption; captured clip kept for Send/Cancel.
    case lockedPaused

    var isRecordingUIActive: Bool {
        switch self {
        case .recording, .willCancel, .locked, .lockedPaused:
            return true
        case .idle, .pressing:
            return false
        }
    }

    var isHoldActive: Bool {
        self == .recording || self == .willCancel
    }

    var isHandsFree: Bool {
        self == .locked || self == .lockedPaused
    }
}

enum VoiceHoldEntryKind: Equatable, Sendable {
    /// Dedicated microphone button: 0ms touch-down feedback and immediate recording prep.
    case micButton
    /// Empty unfocused composer TextField overlay: brief disambiguation window preserves tap-to-type.
    case inputOverlay
}

struct VoiceHoldConfig: Equatable, Sendable {
    var micButtonHoldDelay: TimeInterval = 0.0
    var inputOverlayHoldDelay: TimeInterval = 0.10
    /// Releases earlier than 0.30s after entering recording discard with "说话时间太短".
    var minValidDuration: TimeInterval = 0.30
    /// Upward drag distance (pt) to snap into hands-free lock (target: 60–80pt).
    var lockUpThreshold: CGFloat = 70
    /// Leftward drag distance (pt) to arm cancel (target: 50–60pt).
    var cancelLeftThreshold: CGFloat = 56
    /// Hysteresis distance (pt) when sliding back right to recover from `willCancel`.
    var cancelRecoveryThreshold: CGFloat = 40
    /// Movement threshold (pt) to abort a pending `inputOverlay` press before activation.
    var pressAbortDistance: CGFloat = 18
    /// Upward drag (pt) during `inputOverlay` pending press immediately promotes to recording.
    var pressInstantLockLeadDistance: CGFloat = 14
}

enum VoiceHaptic: Equatable, Sendable {
    case medium
    case light
    case rigid
    case warning
}

enum VoiceHoldEvent: Equatable, Sendable {
    case pressDown(entry: VoiceHoldEntryKind, at: TimeInterval)
    case holdDelayElapsed(at: TimeInterval)
    case dragChanged(translation: CGSize, at: TimeInterval)
    case pressEnded(at: TimeInterval)
    case sendTapped(at: TimeInterval)
    case cancelTapped
    case micButtonTapped(at: TimeInterval)
    case lockRequested(at: TimeInterval)
    case interrupted
    case maxDurationReached
    case startFailed
}

enum VoiceHoldEffect: Equatable, Sendable {
    case none
    case beginRecording(haptic: VoiceHaptic)
    case enterWillCancel(haptic: VoiceHaptic)
    case exitWillCancel
    case enterLocked(haptic: VoiceHaptic)
    case stopAndSend
    case submitRetainedClip
    case submitMaxDurationClip
    case cancelAndDiscard
    case discardTooShort(haptic: VoiceHaptic)
    case cancelPendingPress
    case cancelInterrupted
    case pauseAndRetainClip
    case tapToFocusInput
    case handleStartError
}

/// Pure, deterministic state machine with zero UIKit / AVFoundation dependencies so every
/// transition and threshold can be unit-tested directly.
struct VoiceHoldStateMachine: Equatable, Sendable {
    let config: VoiceHoldConfig
    private(set) var state: VoiceHoldState = .idle
    private(set) var activeEntry: VoiceHoldEntryKind?
    private(set) var isFingerDown: Bool = false
    /// True when the current hands-free `.locked` / `.lockedPaused` session was started by tapping the
    /// dedicated mic button (tap again to finish & transcribe, with cancel pill in the recording bar).
    private(set) var isLockedViaMicToggle: Bool = false
    private(set) var pressStartedAt: TimeInterval?
    private(set) var recordingStartedAt: TimeInterval?

    init(config: VoiceHoldConfig = VoiceHoldConfig()) {
        self.config = config
    }

    mutating func handle(_ event: VoiceHoldEvent) -> VoiceHoldEffect {
        switch event {
        case .pressDown(let entry, let now):
            guard state == .idle else { return .none }
            // Dedicated mic button is strictly tap-to-toggle via `.micButtonTapped(at:)`;
            // never enter hold-to-record mode from the mic button.
            guard entry == .inputOverlay else { return .none }
            activeEntry = entry
            isFingerDown = true
            isLockedViaMicToggle = false
            pressStartedAt = now
            let delay = config.inputOverlayHoldDelay
            if delay <= 0 {
                state = .recording
                recordingStartedAt = now
                return .beginRecording(haptic: .medium)
            } else {
                state = .pressing
                return .none
            }

        case .micButtonTapped(let now):
            switch state {
            case .idle:
                state = .locked
                activeEntry = .micButton
                isFingerDown = false
                isLockedViaMicToggle = true
                pressStartedAt = now
                recordingStartedAt = now
                return .beginRecording(haptic: .medium)
            case .locked:
                let elapsed = now - (recordingStartedAt ?? now)
                reset()
                if elapsed < config.minValidDuration {
                    return .discardTooShort(haptic: .warning)
                }
                return .stopAndSend
            case .lockedPaused:
                reset()
                return .submitRetainedClip
            case .pressing, .recording, .willCancel:
                // Never disrupt an active hold-to-speak gesture on the input overlay.
                return .none
            }

        case .holdDelayElapsed(let now):
            guard state == .pressing else { return .none }
            state = .recording
            recordingStartedAt = now
            return .beginRecording(haptic: .medium)

        case .dragChanged(let translation, let now):
            switch state {
            case .pressing:
                if translation.height <= -config.pressInstantLockLeadDistance,
                   abs(translation.height) > abs(translation.width) {
                    state = .recording
                    recordingStartedAt = now
                    return .beginRecording(haptic: .medium)
                }
                if abs(translation.width) > config.pressAbortDistance
                    || translation.height > config.pressAbortDistance {
                    reset()
                    return .cancelPendingPress
                }
                return .none

            case .recording:
                if isLockGesture(translation) {
                    state = .locked
                    return .enterLocked(haptic: .rigid)
                }
                if isCancelGesture(translation) {
                    state = .willCancel
                    return .enterWillCancel(haptic: .light)
                }
                return .none

            case .willCancel:
                if translation.width > -config.cancelRecoveryThreshold {
                    if isLockGesture(translation) {
                        state = .locked
                        return .enterLocked(haptic: .rigid)
                    }
                    state = .recording
                    return .exitWillCancel
                }
                // Strongly upward drag can still escape into lock even from moderate left offset.
                if translation.height <= -config.lockUpThreshold,
                   abs(translation.height) > abs(translation.width) * 1.1 {
                    state = .locked
                    return .enterLocked(haptic: .rigid)
                }
                return .none

            case .idle, .locked, .lockedPaused:
                return .none
            }

        case .pressEnded(let now):
            switch state {
            case .pressing:
                let shouldFocus = activeEntry == .inputOverlay
                reset()
                return shouldFocus ? .tapToFocusInput : .cancelPendingPress

            case .recording:
                let elapsed = now - (recordingStartedAt ?? now)
                reset()
                if elapsed < config.minValidDuration {
                    return .discardTooShort(haptic: .warning)
                }
                return .stopAndSend

            case .willCancel:
                reset()
                return .cancelAndDiscard

            case .locked, .lockedPaused:
                isFingerDown = false
                activeEntry = nil
                return .none

            case .idle:
                return .none
            }

        case .sendTapped(let now):
            switch state {
            case .locked:
                let elapsed = now - (recordingStartedAt ?? now)
                reset()
                if elapsed < config.minValidDuration {
                    return .discardTooShort(haptic: .warning)
                }
                return .stopAndSend
            case .lockedPaused:
                reset()
                return .submitRetainedClip
            case .idle, .pressing, .recording, .willCancel:
                return .none
            }

        case .cancelTapped:
            switch state {
            case .locked, .lockedPaused, .recording, .willCancel:
                reset()
                return .cancelAndDiscard
            case .pressing:
                reset()
                return .cancelPendingPress
            case .idle:
                return .none
            }

        case .lockRequested(let now):
            switch state {
            case .recording, .willCancel:
                state = .locked
                isFingerDown = false
                isLockedViaMicToggle = false
                activeEntry = nil
                return .enterLocked(haptic: .rigid)
            case .idle, .pressing:
                state = .locked
                isFingerDown = false
                isLockedViaMicToggle = true
                activeEntry = .micButton
                recordingStartedAt = now
                pressStartedAt = now
                return .enterLocked(haptic: .rigid)
            case .locked, .lockedPaused:
                return .none
            }

        case .interrupted:
            switch state {
            case .idle:
                return .none
            case .pressing:
                reset()
                return .cancelPendingPress
            case .recording, .willCancel:
                reset()
                return .cancelInterrupted
            case .locked:
                state = .lockedPaused
                isFingerDown = false
                activeEntry = nil
                return .pauseAndRetainClip
            case .lockedPaused:
                return .none
            }

        case .maxDurationReached:
            switch state {
            case .recording, .willCancel, .locked:
                reset()
                return .submitMaxDurationClip
            case .idle, .pressing, .lockedPaused:
                return .none
            }

        case .startFailed:
            switch state {
            case .idle:
                return .none
            case .pressing:
                reset()
                return .cancelPendingPress
            case .recording, .willCancel, .locked, .lockedPaused:
                reset()
                return .handleStartError
            }
        }
    }

    mutating func reset() {
        state = .idle
        activeEntry = nil
        isFingerDown = false
        isLockedViaMicToggle = false
        pressStartedAt = nil
        recordingStartedAt = nil
    }

    func lockProgress(for translation: CGSize) -> CGFloat {
        guard state == .recording || state == .willCancel, config.lockUpThreshold > 0 else { return 0 }
        return min(max((-translation.height) / config.lockUpThreshold, 0), 1)
    }

    func cancelProgress(for translation: CGSize) -> CGFloat {
        guard state == .recording || state == .willCancel, config.cancelLeftThreshold > 0 else { return 0 }
        return min(max((-translation.width) / config.cancelLeftThreshold, 0), 1)
    }

    private func isLockGesture(_ translation: CGSize) -> Bool {
        translation.height <= -config.lockUpThreshold
            && abs(translation.height) >= abs(translation.width) * 0.75
    }

    private func isCancelGesture(_ translation: CGSize) -> Bool {
        translation.width <= -config.cancelLeftThreshold
            && abs(translation.width) >= abs(translation.height) * 0.75
    }
}

// MARK: - Unified Voice Hold Controller (Shared Across All Voice Entry Points)

@MainActor
final class VoiceHoldController: ObservableObject {
    let recorder = DiaryRecorder()
    let config: VoiceHoldConfig

    @Published private(set) var state: VoiceHoldState = .idle
    @Published private(set) var activeEntry: VoiceHoldEntryKind?
    @Published private(set) var isLockedViaMicToggle: Bool = false
    @Published private(set) var lockProgress: CGFloat = 0
    @Published private(set) var cancelProgress: CGFloat = 0
    @Published private(set) var transientTip: String?
    @Published private(set) var frozenDurationSec: TimeInterval = 0
    @Published private(set) var frozenWaveform: [CGFloat] = Array(repeating: 0.14, count: DiaryRecorder.waveformBarCount)

    private var machine: VoiceHoldStateMachine
    private var retainedClip: DiaryRecordedClip?
    private var holdDelayWorkItem: DispatchWorkItem?
    private var tipDismissTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var recorderCancellable: AnyCancellable?

    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let rigidHaptic = UIImpactFeedbackGenerator(style: .rigid)
    private let warningHaptic = UINotificationFeedbackGenerator()

    private var onClipReady: ((DiaryRecordedClip) -> Void)?
    private var onTapToFocus: (() -> Void)?
    private var onPermissionDenied: (() -> Void)?
    private var onError: ((String) -> Void)?
    private var beforeStart: (() -> Bool)?

    var isUIActive: Bool { state.isRecordingUIActive }
    var isInputPressing: Bool { state == .pressing && activeEntry == .inputOverlay }
    var isMicGestureActive: Bool { activeEntry == .micButton && (state == .recording || state == .willCancel || state == .pressing) }
    var isInputGestureActive: Bool { activeEntry == .inputOverlay && (state == .recording || state == .willCancel || state == .pressing) }

    var displayedElapsedSec: TimeInterval {
        #if DEBUG
        if let previewElapsedSec { return previewElapsedSec }
        #endif
        return state == .lockedPaused ? frozenDurationSec : recorder.elapsedSec
    }

    var displayedWaveform: [CGFloat] {
        #if DEBUG
        if let previewWaveform { return previewWaveform }
        #endif
        return state == .lockedPaused ? frozenWaveform : recorder.waveformSamples
    }

    #if DEBUG
    private var previewElapsedSec: TimeInterval?
    private var previewWaveform: [CGFloat]?

    func configureForScreenshotPreview(
        state: VoiceHoldState,
        isLockedViaMicToggle: Bool,
        elapsedSec: TimeInterval,
        waveform: [CGFloat]
    ) {
        self.state = state
        self.isLockedViaMicToggle = isLockedViaMicToggle
        self.activeEntry = isLockedViaMicToggle ? .micButton : .inputOverlay
        self.previewElapsedSec = elapsedSec
        self.previewWaveform = waveform
    }
    #endif

    init(config: VoiceHoldConfig = VoiceHoldConfig()) {
        self.config = config
        self.machine = VoiceHoldStateMachine(config: config)
        recorderCancellable = recorder.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        recorder.onMaxDurationReached = { [weak self] clip in
            self?.handleMaxDurationReached(clip: clip)
        }
        recorder.onStartError = { [weak self] error in
            self?.handleRecorderStartError(error)
        }
        observeSystemInterruptions()
        prepareHaptics()
    }

    func configure(
        beforeStart: (() -> Bool)? = nil,
        onTapToFocus: (() -> Void)? = nil,
        onClipReady: @escaping (DiaryRecordedClip) -> Void,
        onPermissionDenied: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.beforeStart = beforeStart
        self.onTapToFocus = onTapToFocus
        self.onClipReady = onClipReady
        self.onPermissionDenied = onPermissionDenied
        self.onError = onError
    }

    func prepareHaptics() {
        mediumHaptic.prepare()
        lightHaptic.prepare()
        rigidHaptic.prepare()
    }

    func handleMicTap(isDisabled: Bool) {
        prepareHaptics()
        switch state {
        case .idle:
            guard !isDisabled, canProceedToRecord() else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let effect = machine.handle(.micButtonTapped(at: now))
            syncPublishedState(translation: .zero)
            execute(effect)
        case .locked, .lockedPaused:
            let now = ProcessInfo.processInfo.systemUptime
            let effect = machine.handle(.micButtonTapped(at: now))
            syncPublishedState(translation: .zero)
            execute(effect)
        case .pressing, .recording, .willCancel:
            break
        }
    }

    func handlePressDown(entry: VoiceHoldEntryKind, isDisabled: Bool) {
        guard entry == .inputOverlay else {
            handleMicTap(isDisabled: isDisabled)
            return
        }
        guard !isDisabled, state == .idle else { return }
        prepareHaptics()

        let now = ProcessInfo.processInfo.systemUptime
        let effect = machine.handle(.pressDown(entry: entry, at: now))
        syncPublishedState(translation: .zero)

        if state == .pressing {
            scheduleHoldDelayTimer(seconds: config.inputOverlayHoldDelay)
        }
        execute(effect)
    }

    func handleDragChanged(entry: VoiceHoldEntryKind, translation: CGSize) {
        guard activeEntry == entry else { return }
        let now = ProcessInfo.processInfo.systemUptime

        // If `inputOverlay` is promoted early by upward drag, verify guard & permission before entering recording.
        if state == .pressing,
           translation.height <= -config.pressInstantLockLeadDistance,
           abs(translation.height) > abs(translation.width) {
            cancelHoldDelayTimer()
            guard canProceedToRecord() else {
                machine.reset()
                syncPublishedState(translation: .zero)
                return
            }
        }

        let effect = machine.handle(.dragChanged(translation: translation, at: now))
        if effect != .none {
            cancelHoldDelayTimer()
        }
        syncPublishedState(translation: translation)
        execute(effect)
    }

    func handlePressEnded(entry: VoiceHoldEntryKind) {
        guard activeEntry == entry || (state == .pressing && activeEntry == entry) else { return }
        cancelHoldDelayTimer()
        let now = ProcessInfo.processInfo.systemUptime
        let effect = machine.handle(.pressEnded(at: now))
        syncPublishedState(translation: .zero)
        execute(effect)
    }

    func sendTapped() {
        let now = ProcessInfo.processInfo.systemUptime
        let effect = machine.handle(.sendTapped(at: now))
        syncPublishedState(translation: .zero)
        execute(effect)
    }

    func cancelTapped() {
        cancelHoldDelayTimer()
        let effect = machine.handle(.cancelTapped)
        syncPublishedState(translation: .zero)
        execute(effect)
    }

    /// Accessibility helper allowing VoiceOver users to start a hands-free locked recording directly.
    func startLockedForAccessibility() {
        handleMicTap(isDisabled: false)
    }

    func handleInterruption() {
        guard state != .idle else { return }
        cancelHoldDelayTimer()
        let effect = machine.handle(.interrupted)
        syncPublishedState(translation: .zero)
        execute(effect)
    }

    func handleDisappear() {
        cancelHoldDelayTimer()
        tipDismissTask?.cancel()
        tipDismissTask = nil
        transientTip = nil
        clearRetainedClip()
        machine.reset()
        syncPublishedState(translation: .zero)
        recorder.cancel()
    }

    func clearTransientTip() {
        tipDismissTask?.cancel()
        tipDismissTask = nil
        transientTip = nil
    }

    // MARK: - Internal Coordination

    private func canProceedToRecord() -> Bool {
        if let beforeStart, !beforeStart() {
            return false
        }
        switch DiaryRecorder.currentPermissionStatus() {
        case .granted:
            return true
        case .denied:
            onPermissionDenied?()
            return false
        case .undetermined:
            Task { [weak self] in
                let granted = await self?.recorder.requestPermission() ?? false
                await MainActor.run {
                    guard let self else { return }
                    if granted {
                        self.showTransientTip("已允许麦克风，点按左侧麦克风或按住输入框即可说话")
                    } else {
                        self.onPermissionDenied?()
                    }
                }
            }
            return false
        @unknown default:
            onPermissionDenied?()
            return false
        }
    }

    private func scheduleHoldDelayTimer(seconds: TimeInterval) {
        cancelHoldDelayTimer()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.state == .pressing else { return }
                guard self.canProceedToRecord() else {
                    self.machine.reset()
                    self.syncPublishedState(translation: .zero)
                    return
                }
                let effect = self.machine.handle(.holdDelayElapsed(at: ProcessInfo.processInfo.systemUptime))
                self.syncPublishedState(translation: .zero)
                self.execute(effect)
            }
        }
        holdDelayWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelHoldDelayTimer() {
        holdDelayWorkItem?.cancel()
        holdDelayWorkItem = nil
    }

    private func execute(_ effect: VoiceHoldEffect) {
        switch effect {
        case .none:
            break

        case .beginRecording(let haptic):
            clearTransientTip()
            clearRetainedClip()
            fireHaptic(haptic)
            recorder.beginImmediateRecording()

        case .enterWillCancel(let haptic):
            fireHaptic(haptic)

        case .exitWillCancel:
            break

        case .enterLocked(let haptic):
            fireHaptic(haptic)

        case .stopAndSend:
            stopRecorderAndSend()

        case .submitRetainedClip:
            guard let clip = retainedClip else {
                showTransientTip("说话时间太短，没有录到声音")
                return
            }
            retainedClip = nil
            onClipReady?(clip)

        case .submitMaxDurationClip:
            break

        case .cancelAndDiscard:
            fireHaptic(.light)
            clearRetainedClip()
            recorder.cancel()

        case .discardTooShort(let haptic):
            fireHaptic(haptic)
            clearRetainedClip()
            recorder.cancel()
            showTransientTip("说话时间太短")

        case .cancelPendingPress:
            break

        case .cancelInterrupted:
            clearRetainedClip()
            recorder.cancel()
            showTransientTip("录音已中断，已丢弃")

        case .pauseAndRetainClip:
            pauseLockedRecordingAndRetainClip()

        case .tapToFocusInput:
            onTapToFocus?()

        case .handleStartError:
            clearRetainedClip()
            recorder.cancel()
        }
    }

    private func stopRecorderAndSend() {
        do {
            let clip = try recorder.stop(minAudioDurationSec: DiaryRecorder.minColdStartAudioDurationSec)
            onClipReady?(clip)
        } catch DiaryRecorderError.emptyRecording {
            fireHaptic(.warning)
            showTransientTip("说话时间太短")
        } catch {
            onError?(error.localizedDescription)
            showTransientTip(error.localizedDescription, durationSec: 2.8)
        }
    }

    private func pauseLockedRecordingAndRetainClip() {
        let lastElapsed = recorder.elapsedSec
        let lastWaveform = recorder.waveformSamples
        guard recorder.isRecording else {
            recorder.cancel()
            machine.reset()
            syncPublishedState(translation: .zero)
            showTransientTip("录音已中断，已丢弃")
            return
        }
        do {
            let clip = try recorder.stop(minAudioDurationSec: DiaryRecorder.minColdStartAudioDurationSec)
            retainedClip = clip
            frozenDurationSec = max(lastElapsed, clip.durationSec)
            frozenWaveform = lastWaveform
            showTransientTip("录音已暂停保留", durationSec: 2.0)
        } catch {
            retainedClip = nil
            machine.reset()
            syncPublishedState(translation: .zero)
            showTransientTip("录音太短，已丢弃")
        }
    }

    private func handleMaxDurationReached(clip: DiaryRecordedClip) {
        let effect = machine.handle(.maxDurationReached)
        syncPublishedState(translation: .zero)
        if effect == .submitMaxDurationClip {
            fireHaptic(.medium)
            clearRetainedClip()
            onClipReady?(clip)
        } else {
            DiaryRecorder.deleteFile(clip.fileURL)
        }
    }

    private func handleRecorderStartError(_ error: DiaryRecorderError) {
        let effect = machine.handle(.startFailed)
        syncPublishedState(translation: .zero)
        if effect == .handleStartError {
            clearRetainedClip()
            if case .permissionDenied = error {
                onPermissionDenied?()
            } else {
                onError?(error.localizedDescription)
                showTransientTip(error.localizedDescription, durationSec: 2.8)
            }
        }
    }

    private func clearRetainedClip() {
        if let clip = retainedClip {
            DiaryRecorder.deleteFile(clip.fileURL)
            retainedClip = nil
        }
    }

    private func syncPublishedState(translation: CGSize) {
        let nextState = machine.state
        if state != nextState {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                state = nextState
            }
        }
        activeEntry = machine.activeEntry
        isLockedViaMicToggle = machine.isLockedViaMicToggle
        lockProgress = machine.lockProgress(for: translation)
        cancelProgress = machine.cancelProgress(for: translation)
    }

    private func showTransientTip(_ text: String, durationSec: TimeInterval = 1.6) {
        tipDismissTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            transientTip = text
        }
        let delayNS = UInt64((durationSec * 1_000_000_000).rounded())
        tipDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNS)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.transientTip == text else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                self.transientTip = nil
            }
            self.tipDismissTask = nil
        }
    }

    private func fireHaptic(_ haptic: VoiceHaptic) {
        switch haptic {
        case .medium:
            mediumHaptic.impactOccurred()
            mediumHaptic.prepare()
        case .light:
            lightHaptic.impactOccurred()
            lightHaptic.prepare()
        case .rigid:
            rigidHaptic.impactOccurred()
            rigidHaptic.prepare()
        case .warning:
            warningHaptic.notificationOccurred(.warning)
        }
    }

    private func observeSystemInterruptions() {
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let info = note.userInfo,
                      let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType),
                      type == .began else { return }
                self?.handleInterruption()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleInterruption()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleInterruption()
            }
            .store(in: &cancellables)
    }

    deinit {
        holdDelayWorkItem?.cancel()
        tipDismissTask?.cancel()
        if let clip = retainedClip {
            DiaryRecorder.deleteFile(clip.fileURL)
        }
    }
}

// MARK: - Reusable Mic Button (Tap to Toggle Continuous Hands-Free Recording)

struct VoiceMicButton: View {
    @ObservedObject var controller: VoiceHoldController
    let isDisabled: Bool
    var size: CGFloat = 38
    var hitSize: CGFloat? = nil
    var glassID: String? = nil
    var glassNamespace: Namespace.ID? = nil
    var hideVisuals: Bool = false
    var keepVisibleWhenMicToggle: Bool = false

    var body: some View {
        let touchSize = max(hitSize ?? 44, size)
        let active = controller.isUIActive
        let isPaused = controller.state == .lockedPaused
        let isMicToggleActive = active && controller.isLockedViaMicToggle
        let shouldHide = hideVisuals && !(keepVisibleWhenMicToggle && isMicToggleActive)
        let isInputHoldBusy = active && !isMicToggleActive

        Button {
            controller.handleMicTap(isDisabled: isDisabled)
        } label: {
            ZStack {
                if !shouldHide {
                    ZStack {
                        Image(systemName: iconName(isActive: active, isPaused: isPaused, isMicToggleActive: isMicToggleActive))
                            .font(.system(size: size * (isMicToggleActive ? 0.40 : 0.46), weight: .semibold))
                            .foregroundStyle(active ? Color.white : AppGlassTheme.centerAccent)
                    }
                    .frame(width: size, height: size)
                    .appGlassControl(
                        in: Circle(),
                        tint: glassTint(isActive: active, isPaused: isPaused),
                        tintOpacity: glassTintOpacity(isActive: active, isPaused: isPaused),
                        interactive: true,
                        withShadow: active,
                        shadowRadius: 6,
                        shadowY: 2
                    )
                    .appGlassOptionalID(glassID, in: glassNamespace)
                }
            }
            .frame(width: touchSize, height: touchSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isInputHoldBusy || (isDisabled && !isMicToggleActive))
        .allowsHitTesting(!shouldHide && !isInputHoldBusy)
        .opacity(isDisabled && !isMicToggleActive ? 0.45 : 1.0)
        .accessibilityHidden(shouldHide)
        .accessibilityLabel(isMicToggleActive ? (isPaused ? "发送已保留录音" : "结束录音并转写") : "点击开始录音")
        .accessibilityHint(isMicToggleActive ? "再点一下结束录音并转写" : "点一下开始持续录音，再点一下结束并转写")
        .animation(.easeOut(duration: 0.12), value: active)
        .animation(.easeOut(duration: 0.12), value: isPaused)
    }

    private func glassTint(isActive: Bool, isPaused: Bool) -> Color? {
        if isPaused { return AppGlassTheme.centerButtonTint }
        if isActive { return .red }
        return nil
    }

    private func glassTintOpacity(isActive: Bool, isPaused: Bool) -> Double? {
        if isPaused { return 0.85 }
        if isActive { return 0.84 }
        return nil
    }

    private func iconName(isActive: Bool, isPaused: Bool, isMicToggleActive: Bool) -> String {
        if isMicToggleActive {
            return isPaused ? "arrow.up" : "stop.fill"
        }
        if isActive { return "waveform" }
        return "mic.fill"
    }
}

// MARK: - Hold-to-Speak Input Overlay (Empty Unfocused Composer TextField)

/// Transparent gesture layer mounted via `.overlay { ... }` on a composer `TextField` ONLY while
/// keyboard is hidden, not recording, and text is empty (or while its hold gesture is in flight so
/// SwiftUI never cancels `onEnded` when the `TextField` unmounts during recording).
/// - Short tap (<0.10s): focuses the keyboard seamlessly without flashing or pausing audio.
/// - Hold (>=0.10s or fast upward drag): enters recording with medium haptic + lock lane + bar.
/// - Slide up (~70pt): locks hands-free recording.
/// - Slide left (~56pt): arms cancel; slide back right recovers.
/// - Release while holding: sends if >=0.30s, otherwise discards with "说话时间太短".
struct HoldToSpeakInputOverlay: View {
    @ObservedObject var controller: VoiceHoldController
    let isEnabled: Bool
    let isDisabled: Bool

    @State private var isTouchTracking = false

    var body: some View {
        let interactive = (isEnabled && !isDisabled && controller.state == .idle)
            || controller.isInputGestureActive
            || isTouchTracking
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(controller.isInputPressing ? AppGlassTheme.centerAccent.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
            .allowsHitTesting(interactive)
            .animation(.easeOut(duration: 0.08), value: controller.isInputPressing)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard interactive else { return }
                        if !isTouchTracking {
                            guard controller.state == .idle else { return }
                            isTouchTracking = true
                            controller.handlePressDown(entry: .inputOverlay, isDisabled: isDisabled)
                        } else {
                            controller.handleDragChanged(entry: .inputOverlay, translation: value.translation)
                        }
                    }
                    .onEnded { _ in
                        guard isTouchTracking else { return }
                        isTouchTracking = false
                        controller.handlePressEnded(entry: .inputOverlay)
                    }
            )
    }
}

// MARK: - Floating Slide-Up Lock Lane (Liquid Glass Regular)

struct VoiceRecordingLockLane: View {
    let lockProgress: CGFloat

    var body: some View {
        let clamped = min(max(lockProgress, 0), 1)
        let lockedLook = clamped >= 0.72
        let verticalLift = -clamped * 14
        VStack(spacing: 4) {
            Image(systemName: lockedLook ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(lockedLook ? Color.white : AppGlassTheme.centerAccent)
                .frame(width: 30, height: 30)
                .background(
                    lockedLook ? AppGlassTheme.centerAccent : Color.primary.opacity(0.06),
                    in: Circle()
                )
            Text(lockedLook ? "松手锁定" : "上滑锁定")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(lockedLook ? AppGlassTheme.centerAccent : .secondary)
                .lineLimit(1)
            Image(systemName: "chevron.up")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(AppGlassTheme.centerAccent.opacity(0.55 + clamped * 0.45))
                .offset(y: -clamped * 3)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(minWidth: 52)
        .appGlassControl(
            in: Capsule(),
            material: .regular,
            tint: lockedLook ? AppGlassTheme.centerAccent : nil,
            tintOpacity: lockedLook ? 0.16 : nil,
            interactive: false,
            withShadow: true,
            shadowRadius: 8,
            shadowY: 3
        )
        .scaleEffect(lockedLook ? 1.06 : 1.0)
        .offset(y: verticalLift)
        .animation(.easeOut(duration: 0.10), value: clamped)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Unified Recording Bar (Mic Toggle / Hold / WillCancel / Locked / LockedPaused)

struct DiaryRecordingBar: View {
    @ObservedObject var controller: VoiceHoldController
    var barHeight: CGFloat = 48
    /// When hands-free recording was started via the left mic button, keep the Stop/Send button
    /// right at the leading spot so a second tap at the exact same thumb position finishes & sends.
    var micToggleStopLeading: Bool = true
    /// Set to false when a standalone large mic/stop button stays visible outside the bar (e.g. sheet).
    var showMicToggleStopButton: Bool = true

    @State private var pulseRedDot = false

    var body: some View {
        let state = controller.state
        let isCancelling = state == .willCancel
        let isLocked = state == .locked
        let isPaused = state == .lockedPaused
        let isHandsFree = state.isHandsFree
        let isMicToggleHandsFree = isHandsFree && controller.isLockedViaMicToggle

        HStack(spacing: isHandsFree ? 8 : 10) {
            if isMicToggleHandsFree && micToggleStopLeading && showMicToggleStopButton {
                micToggleStopButton(isPaused: isPaused)
            } else if isHandsFree && !(isMicToggleHandsFree && micToggleStopLeading) {
                cancelPillButton
            } else if !isHandsFree {
                HStack(spacing: 6) {
                    if isCancelling {
                        Image(systemName: "trash.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.red)
                            .scaleEffect(1.12)
                    } else {
                        pulsingDot(size: 9)
                    }

                    Text(diaryDurationText(controller.displayedElapsedSec))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isCancelling ? Color.red : Color.primary)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            if isHandsFree {
                HStack(spacing: 5) {
                    if isPaused {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.orange)
                    } else {
                        pulsingDot(size: 7)
                    }
                    Text(isPaused ? "已暂停 \(diaryDurationText(controller.displayedElapsedSec))" : diaryDurationText(controller.displayedElapsedSec))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isPaused ? Color.orange : Color.primary)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            waveformView(
                samples: controller.displayedWaveform,
                tint: isCancelling ? .red : (isPaused ? .orange : AppGlassTheme.centerAccent)
            )
            .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .center)
            .animation(.linear(duration: 0.08), value: controller.displayedWaveform)

            if isMicToggleHandsFree && micToggleStopLeading {
                cancelPillButton
            } else if isMicToggleHandsFree && showMicToggleStopButton {
                micToggleStopButton(isPaused: isPaused)
            } else if isMicToggleHandsFree {
                EmptyView()
            } else if isHandsFree {
                Button {
                    controller.sendTapped()
                } label: {
                    Text("发送")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: barHeight <= 44 ? 30 : 32)
                        .background(AppGlassTheme.centerAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("发送录音并转写")
            } else {
                HStack(spacing: 3) {
                    if !isCancelling {
                        Image(systemName: "chevron.left")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(isCancelling ? "松开取消" : "左滑取消")
                        .font(.caption.weight(isCancelling ? .bold : .medium))
                        .foregroundStyle(isCancelling ? Color.red : Color.secondary)
                        .lineLimit(1)
                }
                .offset(x: isCancelling ? 0 : -controller.cancelProgress * 8)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.leading, isMicToggleHandsFree && micToggleStopLeading && showMicToggleStopButton ? 4 : 10)
        .padding(.trailing, isMicToggleHandsFree && !micToggleStopLeading && showMicToggleStopButton ? 4 : 10)
        .frame(height: barHeight)
        .appGlassControl(
            in: Capsule(),
            material: .regular,
            tint: barTint(isCancelling: isCancelling, isPaused: isPaused),
            tintOpacity: barTintOpacity(isCancelling: isCancelling, isPaused: isPaused),
            interactive: isHandsFree
        )
        .allowsHitTesting(isHandsFree)
        .accessibilityElement(children: isHandsFree ? .contain : .ignore)
        .accessibilityLabel(accessibilityBarText(isCancelling: isCancelling, isLocked: isLocked, isPaused: isPaused, isMicToggle: isMicToggleHandsFree))
    }

    private func pulsingDot(size: CGFloat) -> some View {
        Circle()
            .fill(Color.red)
            .frame(width: size, height: size)
            .opacity(pulseRedDot ? 0.35 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                    pulseRedDot = true
                }
            }
    }

    private func micToggleStopButton(isPaused: Bool) -> some View {
        let buttonSize = max(32, barHeight - 8)
        return Button {
            controller.handleMicTap(isDisabled: false)
        } label: {
            Image(systemName: isPaused ? "arrow.up" : "stop.fill")
                .font(.system(size: isPaused ? 15 : 14, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: buttonSize, height: buttonSize)
                .background(isPaused ? AppGlassTheme.centerAccent : Color.red, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(isPaused ? "发送已保留录音" : "结束录音并转写")
    }

    private var cancelPillButton: some View {
        Button {
            controller.cancelTapped()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "trash.fill")
                    .font(.caption.weight(.semibold))
                Text("取消")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(.red)
            .padding(.horizontal, 10)
            .frame(height: barHeight <= 44 ? 30 : 32)
            .background(Color.red.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("取消录音")
    }

    private func waveformView(samples: [CGFloat], tint: Color) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                Capsule()
                    .fill(tint)
                    .frame(minWidth: 2, maxWidth: 3, minHeight: max(4, min(22, sample * 22)), maxHeight: max(4, min(22, sample * 22)))
            }
        }
    }

    private func barTint(isCancelling: Bool, isPaused: Bool) -> Color? {
        if isCancelling { return .red }
        if isPaused { return .orange }
        return AppGlassTheme.centerAccent
    }

    private func barTintOpacity(isCancelling: Bool, isPaused: Bool) -> Double? {
        if isCancelling { return 0.22 }
        if isPaused { return 0.14 }
        return 0.08
    }

    private func accessibilityBarText(isCancelling: Bool, isLocked: Bool, isPaused: Bool, isMicToggle: Bool) -> String {
        let dur = diaryDurationText(controller.displayedElapsedSec)
        if isCancelling { return "松开取消录音，已录 \(dur)" }
        if isPaused { return "录音已暂停保留，时长 \(dur)" }
        if isMicToggle { return "持续录音中，时长 \(dur)，再点结束并转写，或点取消" }
        if isLocked { return "免手录音中，时长 \(dur)" }
        return "正在录音，时长 \(dur)，上滑锁定，左滑取消"
    }
}

// MARK: - Unified Composer Recording Overlay (Bar + Lock Lane + Transient Tip)

struct VoiceComposerRecordingOverlay: ViewModifier {
    @ObservedObject var controller: VoiceHoldController
    var barHeight: CGFloat = 48
    var lockAlignment: Alignment = .bottomLeading
    var spacing: CGFloat = 8
    var micToggleStopLeading: Bool = true

    func body(content: Content) -> some View {
        ZStack(alignment: .bottom) {
            content.zIndex(0)

            if controller.isUIActive {
                AppGlassGroup(spacing: spacing) {
                    DiaryRecordingBar(
                        controller: controller,
                        barHeight: barHeight,
                        micToggleStopLeading: micToggleStopLeading
                    )
                }
                .allowsHitTesting(controller.state.isHandsFree)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(1)
            }
        }
        .overlay(alignment: lockAlignment) {
            if controller.state == .recording {
                VoiceRecordingLockLane(lockProgress: controller.lockProgress)
                    .padding(.bottom, barHeight + 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if let tip = controller.transientTip, !tip.isEmpty {
                Text(tip)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .appGlassControl(
                        in: Capsule(),
                        material: .regular,
                        interactive: false,
                        withShadow: true,
                        shadowRadius: 8,
                        shadowY: 3
                    )
                    .padding(.bottom, barHeight + (controller.state == .recording ? 96 : 10))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    func voiceComposerRecordingOverlay(
        controller: VoiceHoldController,
        barHeight: CGFloat = 48,
        lockAlignment: Alignment = .bottomLeading,
        spacing: CGFloat = 8,
        micToggleStopLeading: Bool = true
    ) -> some View {
        modifier(VoiceComposerRecordingOverlay(
            controller: controller,
            barHeight: barHeight,
            lockAlignment: lockAlignment,
            spacing: spacing,
            micToggleStopLeading: micToggleStopLeading
        ))
    }
}

// MARK: - Pending Failed Audio Retry Banner

struct PendingAudioRetryBanner: View {
    let pending: DiaryPendingAudio
    let onRetry: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.badge.exclamationmark")
                    .foregroundStyle(.orange)
                Text("有一段 \(diaryDurationText(pending.durationSec)) 语音未转写，已暂存本地草稿")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
            Text(pending.errorMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button(action: onRetry) {
                    if pending.isRetrying {
                        ProgressView().scaleEffect(0.85)
                    } else {
                        Label("重试转写", systemImage: "arrow.clockwise")
                    }
                }
                .appGlassProminentButton(tint: .orange)
                .controlSize(.small)
                .disabled(pending.isRetrying)

                Button("丢弃录音", role: .destructive, action: onDiscard)
                    .appGlassButton()
                    .controlSize(.small)
                    .disabled(pending.isRetrying)
            }
        }
        .padding(12)
        .appGlassSurface(cornerRadius: 14, tint: .orange, borderTint: .orange, borderWidth: 0.9)
    }
}
