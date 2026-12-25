import Foundation
import AVFoundation
import Combine

enum DiaryRecorderError: LocalizedError {
    case permissionDenied
    case sessionFailed(String)
    case recorderFailed(String)
    case fileTooLarge
    case emptyRecording

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得麦克风权限，请在系统「设置 → 记一笔 → 麦克风」中允许"
        case .sessionFailed(let msg):
            return "麦克风启动失败：\(msg)"
        case .recorderFailed(let msg):
            return "录音失败：\(msg)"
        case .fileTooLarge:
            return "录音文件超过 8 MiB 上限，请缩短到 120 秒以内"
        case .emptyRecording:
            return "说话时间太短，没有录到声音"
        }
    }
}

struct DiaryRecordedClip: Sendable {
    var fileURL: URL
    var durationSec: TimeInterval
    var byteCount: Int
}

/// Serializes AVAudioSession activation/deactivation and AVAudioRecorder creation off the main thread
/// so touch-down UI/haptics stay instantaneous while generation checks prevent stale mic activation.
private final class DiaryAudioSessionWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.jiyibi.app.diary-recorder", qos: .userInitiated)
    private let lock = NSLock()
    private var latestGeneration: UInt64 = 0
    private var isSessionActive = false
    private var activeRecorder: AVAudioRecorder?
    private var activeURL: URL?

    func setLatestGeneration(_ generation: UInt64) {
        lock.lock()
        latestGeneration = generation
        lock.unlock()
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock()
        let match = latestGeneration == generation
        lock.unlock()
        return match
    }

    func start(
        generation: UInt64,
        url: URL,
        maxDuration: TimeInterval,
        onReady: @escaping @Sendable (UInt64, Result<Date, DiaryRecorderError>?) -> Void
    ) {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrent(generation) else {
                onReady(generation, nil)
                return
            }

            let session = AVAudioSession.sharedInstance()
            do {
                // Input-only recording: `.spokenAudio` is incompatible with `.record` (throws OSStatus -50 / paramErr).
                // Always re-apply category + active so recovery after external audio interruptions works reliably.
                try session.setCategory(.record, mode: .default, options: [])
                try session.setActive(true, options: [])
                self.isSessionActive = true
            } catch {
                onReady(generation, .failure(.sessionFailed(error.localizedDescription)))
                return
            }

            guard self.isCurrent(generation) else {
                self.deactivateIfIdle()
                onReady(generation, nil)
                return
            }

            do {
                let rec = try AVAudioRecorder(url: url, settings: settings)
                rec.isMeteringEnabled = true
                _ = rec.prepareToRecord()
                guard rec.record(forDuration: maxDuration) else {
                    DiaryRecorder.deleteFile(url)
                    self.deactivateIfIdle()
                    onReady(generation, .failure(.recorderFailed("无法开始录音")))
                    return
                }
                guard self.isCurrent(generation) else {
                    rec.stop()
                    DiaryRecorder.deleteFile(url)
                    self.deactivateIfIdle()
                    onReady(generation, nil)
                    return
                }
                self.activeRecorder = rec
                self.activeURL = url
                onReady(generation, .success(Date()))
            } catch let err as DiaryRecorderError {
                DiaryRecorder.deleteFile(url)
                self.deactivateIfIdle()
                onReady(generation, .failure(err))
            } catch {
                DiaryRecorder.deleteFile(url)
                self.deactivateIfIdle()
                onReady(generation, .failure(.recorderFailed(error.localizedDescription)))
            }
        }
    }

    /// Reads current metering values while recording; safe to call periodically from timer.
    func pollMeter(generation: UInt64, completion: @escaping @Sendable (UInt64, Float, Bool) -> Void) {
        queue.async { [weak self] in
            guard let self, self.isCurrent(generation), let rec = self.activeRecorder else { return }
            rec.updateMeters()
            completion(generation, rec.averagePower(forChannel: 0), rec.isRecording)
        }
    }

    /// Stops active recorder synchronously so the finalized WAV file is immediately readable.
    /// Only invoked after `isRecording` became true (i.e. `start` already returned off the queue).
    func stopSync(generation: UInt64) -> URL? {
        setLatestGeneration(generation &+ 1)
        return queue.sync {
            let url = self.activeURL
            self.activeRecorder?.stop()
            self.activeRecorder = nil
            self.activeURL = nil
            return url
        }
    }

    /// Deactivates the shared AVAudioSession asynchronously on the serial queue if no newer start superseded it.
    func deactivateAsync(nextGeneration: UInt64) {
        queue.async { [weak self] in
            guard let self, self.isCurrent(nextGeneration), self.activeRecorder == nil else { return }
            self.deactivateIfIdle()
        }
    }

    /// Cancels any active or in-flight recording without blocking the main thread.
    func cancelAsync(nextGeneration: UInt64) {
        setLatestGeneration(nextGeneration)
        queue.async { [weak self] in
            guard let self else { return }
            if let rec = self.activeRecorder {
                rec.stop()
                self.activeRecorder = nil
            }
            if let url = self.activeURL {
                DiaryRecorder.deleteFile(url)
                self.activeURL = nil
            }
            if self.isCurrent(nextGeneration) {
                self.deactivateIfIdle()
            }
        }
    }

    private func deactivateIfIdle() {
        guard isSessionActive, activeRecorder == nil else { return }
        isSessionActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

/// 16kHz mono 16-bit PCM WAV recorder for DeepSeek / Qwen ASR (max 120s, <= 8 MiB).
@MainActor
final class DiaryRecorder: ObservableObject {
    nonisolated static let maxDurationSec: TimeInterval = 120.0
    nonisolated static let maxByteCount: Int = 8 * 1024 * 1024
    nonisolated static let minDurationSec: TimeInterval = 0.30
    nonisolated static let minColdStartAudioDurationSec: TimeInterval = 0.15
    nonisolated static let waveformBarCount: Int = 20

    @Published private(set) var isRecording = false
    @Published private(set) var isPreparing = false
    @Published private(set) var elapsedSec: TimeInterval = 0
    @Published private(set) var level: CGFloat = 0
    @Published private(set) var waveformSamples: [CGFloat] = Array(repeating: 0.14, count: waveformBarCount)

    var isActive: Bool { isPreparing || isRecording }

    var onMaxDurationReached: ((DiaryRecordedClip) -> Void)?
    var onStartError: ((DiaryRecorderError) -> Void)?

    private let worker = DiaryAudioSessionWorker()
    private var currentGeneration: UInt64 = 0
    private var displayTimer: Timer?
    private var uiStartedAt: Date?
    private var audioStartedAt: Date?
    private var breathingPhase: Double = 0
    private var hasActiveURL = false

    nonisolated static func pendingAudioDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport
            .appendingPathComponent("Diary", isDirectory: true)
            .appendingPathComponent("pending_audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dir.path)
        return dir
    }

    nonisolated static func persistForRetry(_ tempURL: URL) -> URL {
        let dir = pendingAudioDirectory()
        let dest = dir.appendingPathComponent("retry-\(UUID().uuidString.lowercased()).wav")
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }
        do {
            try FileManager.default.moveItem(at: tempURL, to: dest)
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dest.path)
            return dest
        } catch {
            if (try? FileManager.default.copyItem(at: tempURL, to: dest)) != nil {
                try? FileManager.default.removeItem(at: tempURL)
                try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dest.path)
                return dest
            }
            return tempURL
        }
    }

    nonisolated static func deleteFile(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    nonisolated static func deleteFile(path: String?) {
        guard let path, !path.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    static func currentPermissionStatus() -> AVAudioApplication.recordPermission {
        AVAudioApplication.shared.recordPermission
    }

    func requestPermission() async -> Bool {
        let current = Self.currentPermissionStatus()
        switch current {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { cont in
                AVAudioApplication.requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    /// Begins preparing the microphone immediately off the main thread while ticking UI elapsed time
    /// and a soft breathing waveform from touch-down (zero perceived delay).
    /// Callers should check `Self.currentPermissionStatus()` synchronously first so `.undetermined`
    /// never enters a fake recording state behind the system prompt.
    func beginImmediateRecording() {
        guard !isRecording, !isPreparing else { return }
        guard Self.currentPermissionStatus() == .granted else {
            onStartError?(.permissionDenied)
            return
        }

        currentGeneration &+= 1
        let gen = currentGeneration
        worker.setLatestGeneration(gen)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("diary-\(UUID().uuidString.lowercased()).wav")

        uiStartedAt = Date()
        audioStartedAt = nil
        elapsedSec = 0
        level = 0.14
        breathingPhase = 0
        waveformSamples = Array(repeating: 0.14, count: Self.waveformBarCount)
        isPreparing = true
        isRecording = false
        hasActiveURL = true
        startTimer()

        worker.start(
            generation: gen,
            url: url,
            maxDuration: Self.maxDurationSec
        ) { [weak self] finishedGen, result in
            Task { @MainActor [weak self] in
                guard let self, self.currentGeneration == finishedGen else { return }
                guard let result else {
                    self.resetStateAfterStop()
                    return
                }
                switch result {
                case .success(let startedDate):
                    self.audioStartedAt = startedDate
                    self.isPreparing = false
                    self.isRecording = true
                case .failure(let err):
                    self.resetStateAfterStop()
                    self.onStartError?(err)
                }
            }
        }
    }

    /// Backwards-compatible async start entry point.
    func start() async throws {
        guard !isRecording, !isPreparing else { return }
        let granted = await requestPermission()
        guard granted else { throw DiaryRecorderError.permissionDenied }
        beginImmediateRecording()
    }

    /// Finalizes the active recording and returns the WAV clip.
    /// `minAudioDurationSec` lets the hold controller use a slightly softer floor (`0.15s`)
    /// when the user's touch hold already exceeded `0.30s` during a cold audio-session startup.
    func stop(minAudioDurationSec: TimeInterval = DiaryRecorder.minDurationSec) throws -> DiaryRecordedClip {
        stopTimer()
        let gen = currentGeneration
        let wasRecording = isRecording
        let audioDuration = audioStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let uiDuration = max(elapsedSec, uiStartedAt.map { Date().timeIntervalSince($0) } ?? 0)

        guard wasRecording, hasActiveURL else {
            cancel()
            throw DiaryRecorderError.emptyRecording
        }

        let stoppedURL = worker.stopSync(generation: gen)
        let nextGen = gen &+ 1
        currentGeneration = nextGen
        worker.deactivateAsync(nextGeneration: nextGen)
        resetStateAfterStop()

        guard let url = stoppedURL else {
            throw DiaryRecorderError.emptyRecording
        }

        let effectiveDuration = max(audioDuration, min(uiDuration, audioDuration + 0.05))
        guard effectiveDuration >= minAudioDurationSec,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int,
              size > 44 else {
            Self.deleteFile(url)
            throw DiaryRecorderError.emptyRecording
        }
        if size > Self.maxByteCount {
            Self.deleteFile(url)
            throw DiaryRecorderError.fileTooLarge
        }
        return DiaryRecordedClip(
            fileURL: url,
            durationSec: min(max(effectiveDuration, audioDuration), Self.maxDurationSec),
            byteCount: size
        )
    }

    func cancel() {
        stopTimer()
        let nextGen = currentGeneration &+ 1
        currentGeneration = nextGen
        worker.cancelAsync(nextGeneration: nextGen)
        resetStateAfterStop()
        elapsedSec = 0
        waveformSamples = Array(repeating: 0.14, count: Self.waveformBarCount)
    }

    private func resetStateAfterStop() {
        stopTimer()
        uiStartedAt = nil
        audioStartedAt = nil
        isPreparing = false
        isRecording = false
        hasActiveURL = false
        level = 0
    }

    private func startTimer() {
        stopTimer()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private func stopTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
    }

    private func tick() {
        guard isPreparing || isRecording else { return }
        let elapsed = uiStartedAt.map { Date().timeIntervalSince($0) } ?? elapsedSec
        elapsedSec = min(elapsed, Self.maxDurationSec)

        if isPreparing {
            breathingPhase += 0.42
            let pulse = CGFloat(0.18 + 0.12 * (0.5 + 0.5 * sin(breathingPhase)))
            level = pulse
            if waveformSamples.count >= Self.waveformBarCount {
                waveformSamples.removeFirst()
            }
            waveformSamples.append(pulse)
            if elapsed >= Self.maxDurationSec {
                cancel()
            }
            return
        }

        let gen = currentGeneration
        if elapsed >= Self.maxDurationSec {
            if let clip = try? stop() {
                onMaxDurationReached?(clip)
            }
            return
        }

        worker.pollMeter(generation: gen) { [weak self] polledGen, db, stillRecording in
            Task { @MainActor [weak self] in
                guard let self, self.currentGeneration == polledGen, self.isRecording else { return }
                // Map [-55 dB, -5 dB] -> [0.08, 1.0]
                let clamped = max(-55.0, min(-5.0, db))
                let normalized = CGFloat((clamped + 55.0) / 50.0)
                let smoothed = max(0.08, normalized)
                self.level = smoothed
                if self.waveformSamples.count >= Self.waveformBarCount {
                    self.waveformSamples.removeFirst()
                }
                self.waveformSamples.append(smoothed)

                if !stillRecording {
                    if let clip = try? self.stop() {
                        self.onMaxDurationReached?(clip)
                    }
                }
            }
        }
    }
}
