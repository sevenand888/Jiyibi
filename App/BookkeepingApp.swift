import SwiftUI
import UIKit

@main
struct BookkeepingApp: App {
    @StateObject private var store = LedgerStore.shared
    @StateObject private var diaryStore = DiaryStore.shared
    @AppStorage("appAppearance") private var appAppearanceRaw = AppAppearance.system.rawValue
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let n = UserDefaults.standard.integer(forKey: "launchCount") + 1
        UserDefaults.standard.set(n, forKey: "launchCount")
        AIParser.migrateIfNeeded()
        Notifier.requestAuth()
        ScreenshotQueueProcessor.registerBackgroundTask()
        ScreenshotQueueProcessor.cleanupExpiredTempImages()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(diaryStore)
                .tint(AppGlassTheme.centerAccent)
                .preferredColorScheme((AppAppearance(rawValue: appAppearanceRaw) ?? .system).colorScheme)
                .onAppear {
                    RecurringStore.shared.runDueCheck(ledger: store)
                    ServerSync.maybeSync(store: store)
                    diaryStore.onAppActive()
                    ScreenshotQueueProcessor.runProtected(trigger: .foreground)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        RecurringStore.shared.runDueCheck(ledger: store)
                        ServerSync.maybeSync(store: store)
                        diaryStore.onAppActive()
                        ScreenshotQueueProcessor.runProtected(trigger: .foreground)
                    } else if phase == .background {
                        diaryStore.onAppBackground()
                        ScreenshotQueueProcessor.scheduleBackgroundTask()
                    }
                }
                .onOpenURL { url in
                    // jiyibi://screenshot — reuse the exact same capture/queue pipeline as AppIntent
                    guard url.scheme == "jiyibi", url.host == "screenshot" else { return }
                    let startedAt = ContinuousClock.now
                    let img = UIPasteboard.general.image
                    Task {
                        _ = await ScreenshotCapturePipeline.handle(
                            image: img,
                            imageData: nil,
                            imageBytes: 0,
                            source: "url_scheme",
                            emitDialogMode: false,
                            syncBudgetEnabled: false,
                            startedAt: startedAt
                        )
                    }
                }
        }
    }
}
