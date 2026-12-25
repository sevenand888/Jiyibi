import Foundation
import Combine
import UIKit
import UserNotifications
import Network

enum DiarySegment: String, CaseIterable, Identifiable {
    case record = "记录"
    case book = "日记本"
    case analysis = "分析"
    var id: String { rawValue }
}

enum DiaryFeedbackTone {
    case success
    case info
    case warning
    case error
}

struct DiaryFeedback: Equatable, Identifiable {
    let id = UUID()
    let message: String
    let tone: DiaryFeedbackTone
}

@MainActor
final class DiaryStore: ObservableObject {
    static let shared = DiaryStore()

    // MARK: - Navigation & Tabs
    @Published var selectedMainTab: Int = 0
    @Published var selectedSegment: DiarySegment = .record

    // MARK: - Persisted Domain State
    @Published var entries: [DiaryEntry] = []
    @Published var digestsByDay: [String: DiaryDailyDigest] = [:]
    /// iRecorder work-session cards by day ("上班干了啥"), refreshed on sync
    /// and cached locally so the diary section survives offline launches.
    @Published var workCardsByDay: [String: [WorkSessionCardPayload]] = DiaryStore.loadCachedWorkCards()
    @Published var reports: [DiaryAnalysisReport] = []
    @Published var unsyncedCount: Int = 0
    @Published var pendingConflicts: [DiaryConflictItem] = []
    @Published var pendingDigestConflicts: [DiaryDigestConflictItem] = []

    // MARK: - Daily Digest Runtime State
    @Published var generatingDigestDays: Set<String> = []
    @Published var digestErrors: [String: String] = [:]
    @Published var isOnWiFi: Bool = false
    @Published var saverPromptFeature: String? = nil

    // MARK: - Ephemeral Draft & Voice State (NEVER persisted until confirmed)
    @Published var activeDraft: DiaryDraft?
    @Published var composerPhotos: [DiaryPhoto] = []
    @Published var isAddingPhotos: Bool = false
    @Published var pendingAudio: DiaryPendingAudio?
    @Published var isProcessing: Bool = false
    @Published var processingLabel: String = ""
    @Published var feedback: DiaryFeedback?
    var lastShownFeedbackMessage: String?
    var lastShownFeedbackTone: DiaryFeedbackTone?
    var lastShownFeedbackAt: Date = .distantPast
    var feedbackDismissTask: Task<Void, Never>?
    var feedbackSleepOperation: @Sendable (UInt64) async throws -> Void = { ns in
        try await Task.sleep(nanoseconds: ns)
    }

    // MARK: - Optional Aliyun OSS Photo Upload State
    @Published var ossConfig: DiaryOSSConfig = DiaryOSSConfig.loadCurrent()
    @Published var isUploadingPhotos: Bool = false
    @Published var lastPhotoUploadMessage: String = ""
    @Published var lastPhotoUploadSuccess: Bool = true
    @Published var localPhotoStorageBytes: Int64 = 0
    @Published var ossFullCacheBytes: Int64 = 0
    @Published var isSlimmingPhotos: Bool = false

    // MARK: - Home Quick Bookkeeping State
    @Published var homePendingBill: ParsedBill?
    @Published var homePendingBillWarning: String?
    @Published var homePendingBillASRFallbackNotice: String?
    @Published var homePendingAudio: DiaryPendingAudio?
    @Published var homeIsProcessing: Bool = false
    @Published var homeErrorMessage: String?

    // MARK: - Sync Status
    @Published var serverURL: String {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: "diaryServerURL")
            dataConsent = consentStore.consent(for: serverURL)
        }
    }
    @Published var dataConsent: DiaryDataConsent = .allOff
    @Published var isSyncing: Bool = false
    @Published var lastSyncAt: Int64 = 0
    @Published var lastSyncMessage: String = ""
    @Published var lastSyncSuccess: Bool = true
    @Published var lastHealth: DiaryHealthResponse?

    // MARK: - Preferences
    @Published var dayRolloverHour: Int {
        didSet {
            let clamped = DiaryCalendar.clampedRolloverHour(dayRolloverHour)
            if clamped != dayRolloverHour {
                dayRolloverHour = clamped
                return
            }
            UserDefaults.standard.set(dayRolloverHour, forKey: "diaryRolloverHour")
        }
    }
    @Published var nightlyReminderEnabled: Bool {
        didSet {
            UserDefaults.standard.set(nightlyReminderEnabled, forKey: "diaryNightlyReminderEnabled")
            rescheduleNotifications()
        }
    }
    @Published var nightlyReminderHour: Int {
        didSet {
            UserDefaults.standard.set(nightlyReminderHour, forKey: "diaryNightlyReminderHour")
            rescheduleNotifications()
        }
    }
    @Published var nightlyReminderMinute: Int {
        didSet {
            UserDefaults.standard.set(nightlyReminderMinute, forKey: "diaryNightlyReminderMinute")
            rescheduleNotifications()
        }
    }
    @Published var weeklyReminderEnabled: Bool {
        didSet {
            UserDefaults.standard.set(weeklyReminderEnabled, forKey: "diaryWeeklyReminderEnabled")
            rescheduleNotifications()
        }
    }


    let db: DiaryDB
    let capabilityCache = DiaryCapabilityCache()
    let consentStore = DiaryDataConsentStore()
    var activeSyncTask: Task<Void, Never>?
    var loaded = false
    var monitoringStarted = false
    var pathMonitor: NWPathMonitor?
    let pathMonitorQueue = DispatchQueue(label: "jiyibi.diary.network")
    var realtimeDebounceTask: Task<Void, Never>?
    var pendingRealtimeDayKey: String?
    var rolloverTimerTask: Task<Void, Never>?
    var idleBackgroundTask: Task<Void, Never>?
    var activeBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    var syncRequestedWhileRunning = false
    var isConfirmingDraft = false
    var pendingConfirmationDraftIDs = Set<UUID>()
    var lastSyncAttemptAt: Date?
    var lastPhotoUploadAttemptAt: Date?
    private var cancellables = Set<AnyCancellable>()
    private static let realtimeDebounceNanoseconds: UInt64 = 25_000_000_000

    init(db: DiaryDB = .shared) {
        self.db = db
        let savedURL = UserDefaults.standard.string(forKey: "diaryServerURL")
        let resolvedURL = (savedURL?.isEmpty == false) ? savedURL! : DiarySyncClient.defaultServerURL
        self.serverURL = resolvedURL
        self.dataConsent = consentStore.consent(for: resolvedURL)
        if UserDefaults.standard.object(forKey: "diaryRolloverHour") != nil {
            self.dayRolloverHour = DiaryCalendar.clampedRolloverHour(UserDefaults.standard.integer(forKey: "diaryRolloverHour"))
        } else {
            self.dayRolloverHour = 4
        }
        self.nightlyReminderEnabled = UserDefaults.standard.bool(forKey: "diaryNightlyReminderEnabled")
        if UserDefaults.standard.object(forKey: "diaryNightlyReminderHour") != nil {
            self.nightlyReminderHour = UserDefaults.standard.integer(forKey: "diaryNightlyReminderHour")
        } else {
            self.nightlyReminderHour = 22
        }
        if UserDefaults.standard.object(forKey: "diaryNightlyReminderMinute") != nil {
            self.nightlyReminderMinute = UserDefaults.standard.integer(forKey: "diaryNightlyReminderMinute")
        } else {
            self.nightlyReminderMinute = 30
        }
        if UserDefaults.standard.object(forKey: "diaryWeeklyReminderEnabled") != nil {
            self.weeklyReminderEnabled = UserDefaults.standard.bool(forKey: "diaryWeeklyReminderEnabled")
        } else {
            self.weeklyReminderEnabled = true
        }
        AIModeStore.migrateIfNeeded()

        NotificationCenter.default.publisher(for: .diaryOpenTabRequested)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self else { return }
                self.selectedMainTab = 1
                if let target = note.object as? String {
                    switch target {
                    case "analysis": self.selectedSegment = .analysis
                    case "book": self.selectedSegment = .book
                    default: self.selectedSegment = .record
                    }
                }
            }
            .store(in: &cancellables)
    }

    deinit {
        pathMonitor?.cancel()
        realtimeDebounceTask?.cancel()
        rolloverTimerTask?.cancel()
        idleBackgroundTask?.cancel()
        feedbackDismissTask?.cancel()
    }

}
