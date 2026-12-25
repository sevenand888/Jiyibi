import AppIntents
import UIKit
import Foundation

/// Shortcut: Take Screenshot -> compress & dispatch image to multimodal AI -> return immediately.
/// Valid AI results are recorded directly; failed parsing keeps a manual review with OCR fallback.
struct RecordScreenshotIntent: AppIntent {
    static var title: LocalizedStringResource = "截图记账"
    static var description = IntentDescription("识别微信/支付宝账单截图并记账")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "截图")
    var image: IntentFile

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let startedAt = ContinuousClock.now
        let data = image.data
        let result = await ScreenshotCapturePipeline.handle(
            image: nil,
            imageData: data,
            imageBytes: data.count,
            source: "intent",
            emitDialogMode: true,
            syncBudgetEnabled: false,
            startedAt: startedAt
        )
        return .result(dialog: IntentDialog(stringLiteral: result.dialogMessage))
    }
}

/// Shortcut / Siri quick manual record.
struct QuickRecordIntent: AppIntent {
    static var title: LocalizedStringResource = "快速记一笔"
    static var description = IntentDescription("手动记一笔支出或收入")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "金额")
    var amount: Double

    @Parameter(title: "分类", default: "餐饮")
    var category: String

    @Parameter(title: "备注", default: "")
    var note: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard amount > 0, amount.isFinite else {
            return .result(dialog: "金额必须大于 0")
        }
        let cat = category.trimmingCharacters(in: .whitespacesAndNewlines)
        let tx = Tx(type: .expense, amountCents: Int((amount * 100).rounded()),
                    category: cat.isEmpty ? "其他" : cat,
                    note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                    merchant: "", platform: "", date: Date(), source: "shortcut")
        let result = await MainActor.run {
            Self.record(tx, store: LedgerStore.shared) { saved in
                ServerSync.sync(store: LedgerStore.shared)
                Notifier.send(title: "已记账", body: "支出 \(yuan(saved.amount)) · \(saved.category)")
            }
        }
        switch result {
        case .added:
            return .result(dialog: IntentDialog(stringLiteral: "已记支出 \(yuan(amount))，\(tx.category)"))
        case .duplicateSameId, .duplicateContent:
            return .result(dialog: "这笔记录已存在，没有重复记账")
        case .persistenceFailed:
            return .result(dialog: "账本保存失败，未新增记录，请打开 App 查看后重试")
        }
    }

    @MainActor
    static func record(_ tx: Tx, store: LedgerStore, onAdded: (Tx) -> Void) -> LedgerStore.AddTxResult {
        let result = store.addWithResult(tx)
        if result == .added { onAdded(tx) }
        return result
    }
}

struct BookkeepingShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RecordScreenshotIntent(),
                    phrases: ["用\(.applicationName)截图记账", "\(.applicationName)记账"],
                    shortTitle: "截图记账",
                    systemImageName: "camera.viewfinder")
        AppShortcut(intent: QuickRecordIntent(),
                    phrases: ["用\(.applicationName)快速记一笔"],
                    shortTitle: "快速记一笔",
                    systemImageName: "plus.circle")
    }
}
