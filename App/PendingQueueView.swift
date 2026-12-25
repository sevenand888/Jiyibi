import SwiftUI
import UIKit

// MARK: - Pending Confirmation Queue (Classification + XiaoEr Context Notes + Missed Expenses)

struct PendingQueueView: View {
    var useSettingsRoute: Bool = false

    @EnvironmentObject var ledgerStore: LedgerStore
    @EnvironmentObject var diaryStore: DiaryStore
    @ObservedObject private var reviewStore = PendingReviewStore.shared
    @ObservedObject private var ruleStore = CategoryRuleStore.shared

    @State private var editingItem: PendingReviewItem?
    @StateObject private var toast = AppToastController()
    @State private var isRefreshing = false
    @State private var retryingJobIds: Set<UUID> = []
    @State private var isRetryingAllQueue = false
    @State private var queueCounts = ScreenshotQueueCounts()

    private var categoryRulesRowLabel: some View {
        HStack {
            Label("管理本地分类规则", systemImage: "list.bullet.rectangle.portrait")
            Spacer(minLength: 8)
            Text("\(ruleStore.activeRules.count) 条")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func showToast(_ msg: String, tone: Color = .green, kind: AppToastKind = .success) {
        toast.show(msg, kind: kind, tint: tone)
    }

    var body: some View {
        let clsItems = reviewStore.classificationItems
        let prodItems = reviewStore.productPendingItems
        let scrConfirmItems = reviewStore.screenshotConfirmItems
        let scrItems = reviewStore.screenshotFailedItems
        let ctxItems = reviewStore.contextNoteItems
        let missedItems = reviewStore.missedExpenseItems

        List {
            if reviewStore.totalCount == 0 && queueCounts.pending == 0 && queueCounts.running == 0 {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(.green)
                        Text("队列已清零")
                            .font(.headline)
                        Text(PendingReviewStore.xiaoerBillCandidatesEnabled
                             ? "没有待确认分类、截图、备注或漏记候选"
                             : "没有待确认分类、商品或截图任务")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                }
            }

            if queueCounts.pending > 0 || queueCounts.running > 0 {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("后台 AI 解析中（\(queueCounts.pending + queueCounts.running) 笔）")
                                .font(.subheadline.weight(.semibold))
                            Text("收到准确结果前不生成占位账单、不进流水；完成后将出现在下方待确认。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if !scrConfirmItems.isEmpty {
                Section {
                    ForEach(scrConfirmItems) { item in
                        screenshotConfirmCard(item)
                    }
                } header: {
                    Text("AI 已识别 · 待确认入账（\(scrConfirmItems.count)）")
                } footer: {
                    Text("以下由 AI 直接看图解析得出，尚未写入流水。核对无误后点「确认入账」。")
                }
            }

            if !scrItems.isEmpty {
                Section {
                    ForEach(scrItems) { item in
                        screenshotFailedCard(item)
                    }
                } header: {
                    Text("截图兜底 / 待核对（\(scrItems.count)）")
                } footer: {
                    Text("省钱模式或 AI 未成功/不支持图片时，才使用本地 OCR 兜底并保留原文，不会误写正式账本。")
                }
            }

            if !clsItems.isEmpty {
                Section {
                    ForEach(clsItems) { item in
                        classificationCard(item)
                    }
                } header: {
                    Text("待确认分类（\(clsItems.count)）")
                } footer: {
                    Text("确认或改分类会生成本地规则，下次同商户直接命中且不再调 AI；平台名与错位样本不生成规则。")
                }
            }

            if !prodItems.isEmpty {
                Section {
                    ForEach(prodItems) { item in
                        productPendingCard(item)
                    }
                } header: {
                    Text("商品待确认（\(prodItems.count)）")
                } footer: {
                    Text("商品没识别到时大字暂用商户名占位，点「改商品」填实际商品后移出队列。")
                }
            }

            if PendingReviewStore.xiaoerBillCandidatesEnabled && !ctxItems.isEmpty {
                Section {
                    ForEach(ctxItems) { item in
                        contextNoteCard(item)
                    }
                } header: {
                    Text("备注上下文候选（\(ctxItems.count)）")
                } footer: {
                    Text("来自足迹或未归属小耳转写，确认后才会写入对应账单备注。")
                }
            }

            if PendingReviewStore.xiaoerBillCandidatesEnabled && !missedItems.isEmpty {
                Section {
                    ForEach(missedItems) { item in
                        missedExpenseCard(item)
                    }
                } header: {
                    Text("疑似漏记候选（\(missedItems.count)）")
                } footer: {
                    Text("小耳声纹未校准，候选仅供参考；点确认后才会入账。")
                }
            }

            Section("工具与规则") {
                if queueCounts.pending > 0 || queueCounts.running > 0 || queueCounts.awaitingConfirmation > 0 || queueCounts.needsManual > 0 {
                    LabeledContent(
                        "截图后台队列",
                        value: "待处理 \(queueCounts.pending) / 处理中 \(queueCounts.running) / 待确认 \(queueCounts.awaitingConfirmation) / 待人工 \(queueCounts.needsManual)"
                    )
                    .font(.caption)
                    Button {
                        retryAllScreenshotJobs()
                    } label: {
                        HStack {
                            Label("立即重试全部截图任务", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if isRetryingAllQueue { ProgressView().scaleEffect(0.8) }
                        }
                    }
                    .disabled(isRetryingAllQueue)
                }

                Button {
                    let count = reviewStore.scanHistoricalOtherCandidates(txs: ledgerStore.txs)
                    showToast(count > 0 ? "已生成 \(count) 笔历史「其他」候选" : "没有新的历史「其他」候选", tone: count > 0 ? .blue : .secondary, kind: .info)
                } label: {
                    Label("扫描历史「其他」出候选（不自动改账）", systemImage: "magnifyingglass")
                }

                // Disabled by default: Xiaoer audio recording is inaccurate;
                // hide entry while keeping code recoverable via xiaoerBillCandidatesEnabled.
                if PendingReviewStore.xiaoerBillCandidatesEnabled {
                    Button {
                        guard !isRefreshing else { return }
                        isRefreshing = true
                        Task {
                            await diaryStore.refreshXiaoerCandidates(silent: false)
                            await MainActor.run {
                                isRefreshing = false
                                showToast("已刷新服务端候选", tone: .green)
                            }
                        }
                    } label: {
                        HStack {
                            Label("拉取小耳备注/漏记候选", systemImage: "arrow.clockwise")
                            Spacer()
                            if isRefreshing { ProgressView().scaleEffect(0.8) }
                        }
                    }
                }

                if useSettingsRoute {
                    NavigationLink(value: SettingsRoute.categoryRules) {
                        categoryRulesRowLabel
                    }
                } else {
                    NavigationLink {
                        CategoryRulesView()
                    } label: {
                        categoryRulesRowLabel
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .appGlassListCanvas()
        .navigationTitle("待确认队列")
        .navigationBarTitleDisplayMode(.inline)
        .floatingTabBarScrollClearance()
        .refreshable {
            if PendingReviewStore.xiaoerBillCandidatesEnabled {
                await diaryStore.refreshXiaoerCandidates(silent: true)
            }
            refreshQueueCounts()
        }
        .onAppear {
            refreshQueueCounts()
        }
        .onReceive(NotificationCenter.default.publisher(for: ScreenshotQueue.didChangeNotification)) { _ in
            refreshQueueCounts()
        }
        .sheet(item: $editingItem) { item in
            PendingItemEditSheet(item: item) { action in
                handleSheetAction(item: item, action: action)
            }
        }
        .overlay(alignment: .bottom) {
            if !toast.message.isEmpty {
                Text(toast.message)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .appGlassToast(tint: toast.tint)
                    .padding(.bottom, CenterPlusTabBarMetrics.toastBottomPadding)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .toastDismissGestures(direction: .down) { toast.clear() }
            }
        }
        .animation(.spring(duration: 0.25), value: toast.message)
    }

    // MARK: - Cards

    private func classificationCard(_ item: PendingReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                CategoryIconBadge(category: item.suggestedCategory, type: item.txType, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.merchant.isEmpty ? (item.note.isEmpty ? "未填商户" : item.note) : item.merchant)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(item.eventTime, format: .dateTime.month().day().hour().minute())
                        if item.kind == .historicalOther {
                            Text("历史其他")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.purple.opacity(0.14), in: Capsule())
                                .foregroundStyle(.purple)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text((item.txType == .expense ? "-" : "+") + yuan(Double(item.amountCents) / 100.0))
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .foregroundStyle(item.txType == .income ? Color.green : Color.primary)
            }

            if !item.note.isEmpty && !item.merchant.isEmpty {
                Text("备注：\(item.note)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                Text(item.reason.isEmpty ? "请确认分类" : item.reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if item.blocksRuleLearning {
                    Spacer(minLength: 4)
                    Text("不学规则")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 8) {
                Button {
                    confirmClassification(item, chosenCategory: item.suggestedCategory)
                } label: {
                    Text("确认「\(item.suggestedCategory)」")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 34)
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)

                Button {
                    editingItem = item
                } label: {
                    Text("改分类")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 34)
                }
                .appGlassButton()
                .controlSize(.small)

                Button {
                    guard reviewStore.remove(id: item.id) else {
                        showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
                        return
                    }
                    showToast("已忽略，未生成规则", tone: .secondary, kind: .info)
                } label: {
                    Text("忽略")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private func screenshotConfirmCard(_ item: PendingReviewItem) -> some View {
        let titleText = item.note.isEmpty ? (item.merchant.isEmpty ? item.suggestedCategory : item.merchant) : item.note
        let subtitleParts = [
            CategoryHierarchy.displayPath(item.suggestedCategory, type: item.txType),
            item.merchant,
            item.paymentMethod ?? "",
            item.platform ?? ""
        ].filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                CategoryIconBadge(category: item.suggestedCategory, type: item.txType, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(item.eventTime, format: .dateTime.month().day().hour().minute())
                        Text("AI 已识别")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AppGlassTheme.centerAccent.opacity(0.14), in: Capsule())
                            .foregroundStyle(AppGlassTheme.centerAccent)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text((item.txType == .expense ? "-" : "+") + yuan(Double(item.amountCents) / 100.0))
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .foregroundStyle(item.txType == .income ? Color.green : Color.primary)
            }

            if !subtitleParts.isEmpty {
                Text(subtitleParts.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if !item.reason.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(item.reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button {
                    confirmScreenshotPending(
                        item,
                        txType: item.txType,
                        amountCents: item.amountCents,
                        category: item.suggestedCategory,
                        merchant: item.merchant,
                        note: item.note,
                        date: item.eventTime
                    )
                } label: {
                    Text("确认入账")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 34)
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)

                Button {
                    editingItem = item
                } label: {
                    Text("编辑")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 34)
                }
                .appGlassButton()
                .controlSize(.small)

                Button {
                    dismissScreenshotFailure(item)
                } label: {
                    Text("忽略")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private func screenshotFailedCard(_ item: PendingReviewItem) -> some View {
        let isRetrying = item.queueJobId.map { retryingJobIds.contains($0) } ?? false
        let unsupported = item.isImageUnsupported == true
        let isFallback = item.isOCRFallback == true || (item.ocrText?.isEmpty == false)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                CategoryIconBadge(category: item.suggestedCategory, type: item.txType, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.merchant.isEmpty ? (item.note.isEmpty ? "待核对截图" : item.note) : item.merchant)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(item.createdAt, format: .dateTime.month().day().hour().minute())
                        Text(unsupported ? "模型不支持图片 · OCR 兜底" : (isFallback ? "OCR 兜底" : "待人工"))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background((unsupported ? Color.red : Color.orange).opacity(0.14), in: Capsule())
                            .foregroundStyle(unsupported ? Color.red : Color.orange)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text(item.amountCents > 0 ? yuan(Double(item.amountCents) / 100.0) : "待填金额")
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .foregroundStyle(item.amountCents > 0 ? Color.primary : Color.orange)
            }

            HStack(alignment: .top, spacing: 6) {
                Image(systemName: unsupported ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(unsupported ? .red : .orange)
                Text(item.reason.isEmpty ? "AI 解析未成功，请查看 OCR 并核对" : item.reason)
                    .font(.caption2)
                    .foregroundStyle(unsupported ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if unsupported {
                Button {
                    DiaryStore.shared.selectedMainTab = 3
                } label: {
                    Label("去 AI 设置换支持图片的模型", systemImage: "gearshape")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
            }

            if let ocr = item.ocrText, !ocr.isEmpty {
                DisclosureGroup("查看 OCR 原文") {
                    Text(ocr)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .appGlassSurface(cornerRadius: 8)
                }
                .font(.caption.weight(.medium))
            }

            HStack(spacing: 8) {
                Button {
                    retryScreenshotItem(item)
                } label: {
                    HStack(spacing: 4) {
                        if isRetrying {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles")
                        }
                        Text(isRetrying ? "解析中…" : "重新 AI 解析")
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 34)
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)
                .disabled(isRetrying || item.queueJobId == nil || (item.ocrText?.isEmpty ?? true))

                Button {
                    editingItem = item
                } label: {
                    Text("核对入账")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 34)
                }
                .appGlassButton()
                .controlSize(.small)

                Button {
                    dismissScreenshotFailure(item)
                } label: {
                    Text("忽略")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private func productPendingCard(_ item: PendingReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                CategoryIconBadge(category: item.suggestedCategory, type: item.txType, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.merchant.isEmpty ? item.suggestedCategory : item.merchant)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("\(item.suggestedCategory) · ")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    + Text(item.eventTime, format: .dateTime.month().day().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text((item.txType == .expense ? "-" : "+") + yuan(Double(item.amountCents) / 100.0))
                    .font(.subheadline.monospacedDigit().weight(.bold))
            }
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                Text(item.reason.isEmpty ? "商品没识别到，请改成实际商品" : item.reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button {
                    editingItem = item
                } label: {
                    Text("改商品")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 34)
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)
                Button {
                    guard reviewStore.remove(id: item.id) else {
                        showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
                        return
                    }
                    showToast("已忽略，保留商户名占位", tone: .secondary, kind: .info)
                } label: {
                    Text("忽略")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private func contextNoteCard(_ item: PendingReviewItem) -> some View {
        let linkedTx = item.txId.flatMap { id in ledgerStore.txs.first(where: { $0.id == id }) }
        return VStack(alignment: .leading, spacing: 8) {
            if !item.attributionVerified {
                unattributedWarningBadge(item.attributionWarning)
            } else {
                Label("设备足迹匹配", systemImage: "location.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.teal)
            }

            if let tx = linkedTx {
                HStack {
                    Text(tx.merchant.isEmpty ? tx.category : tx.merchant)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(yuan(tx.amount))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                }
            } else {
                Text("日期：\(item.dayKey)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("建议备注：\(item.suggestedNote)")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)

            if !item.evidenceSnippet.isEmpty {
                Text("线索：\(item.evidenceSnippet)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            HStack(spacing: 8) {
                Button {
                    acceptContextNote(item, finalNote: item.suggestedNote)
                } label: {
                    Text("采纳备注")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)
                .disabled(linkedTx == nil)

                Button {
                    editingItem = item
                } label: {
                    Text("编辑")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 34)
                }
                .appGlassButton()
                .controlSize(.small)
                .disabled(linkedTx == nil)

                Button {
                    dismissServerCandidate(item)
                } label: {
                    Text("忽略")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private func missedExpenseCard(_ item: PendingReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            unattributedWarningBadge(item.attributionWarning)

            HStack(spacing: 10) {
                CategoryIconBadge(category: item.suggestedCategory, type: .expense, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(item.suggestedCategory)\(item.merchant.isEmpty ? "" : " · \(item.merchant)")")
                        .font(.subheadline.weight(.semibold))
                    Text("\(item.dayKey) · \(item.eventTime, format: .dateTime.hour().minute())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(item.amountCents > 0 ? yuan(Double(item.amountCents) / 100.0) : "待填金额")
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .foregroundStyle(.orange)
            }

            if !item.evidenceSnippet.isEmpty {
                Text("原文片段：\(item.evidenceSnippet)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .appGlassSurface(cornerRadius: 8)
            }

            HStack(spacing: 8) {
                Button {
                    editingItem = item
                } label: {
                    Text("确认并入账")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)

                Button {
                    dismissServerCandidate(item)
                } label: {
                    Text("不是我的·忽略")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private func unattributedWarningBadge(_ warning: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
            Text(warning.isEmpty ? "出处未经归属确认（小耳声纹未校准，isMe 不可靠）" : warning)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Actions

    private func confirmClassification(_ item: PendingReviewItem, chosenCategory: String) {
        let normCat = CategorySystem.normalize(chosenCategory, type: item.txType)
        if let txId = item.txId, let tx = ledgerStore.txs.first(where: { $0.id == txId }) {
            ledgerStore.update(
                id: tx.id,
                type: tx.type,
                amountCents: tx.amountCents,
                category: normCat,
                note: tx.note,
                merchant: tx.merchant,
                date: tx.date
            )
            ServerSync.sync(store: ledgerStore)
        }
        let createdRule = ruleStore.confirmRule(
            merchant: item.merchant,
            content: item.note,
            type: item.txType,
            category: normCat
        )
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if let createdRule {
            let label = createdRule.mealTimeSplit ? "餐饮（按时段分餐次）" : createdRule.category
            showToast("已确认「\(normCat)」· 生成规则：\(createdRule.pattern) → \(label)")
        } else {
            showToast("已确认「\(normCat)」（此条未生成规则）", tone: .blue, kind: .info)
        }
    }

    private func acceptContextNote(_ item: PendingReviewItem, finalNote: String) {
        let trimmed = finalNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let txId = item.txId,
              let tx = ledgerStore.txs.first(where: { $0.id == txId }) else { return }
        let mergedNote = tx.note.isEmpty ? trimmed : (tx.note.contains(trimmed) ? tx.note : "\(tx.note) · \(trimmed)")
        ledgerStore.update(
            id: tx.id,
            type: tx.type,
            amountCents: tx.amountCents,
            category: tx.category,
            note: mergedNote,
            merchant: tx.merchant,
            date: tx.date
        )
        ServerSync.sync(store: ledgerStore)
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        if let sid = item.serverCandidateId {
            Task { await diaryStore.resolveXiaoerCandidate(id: sid, action: "accept") }
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("已更新账单备注")
    }

    private func acceptMissedExpense(_ item: PendingReviewItem, amountCents: Int, category: String, merchant: String, note: String) {
        guard amountCents > 0 else { return }
        let tx = Tx(
            type: .expense,
            amountCents: amountCents,
            category: CategorySystem.normalize(category, type: .expense),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            merchant: merchant.trimmingCharacters(in: .whitespacesAndNewlines),
            platform: "",
            date: item.eventTime,
            source: "xiaoer_confirmed"
        )
        ledgerStore.add(tx)
        ServerSync.sync(store: ledgerStore)
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        if let sid = item.serverCandidateId {
            Task { await diaryStore.resolveXiaoerCandidate(id: sid, action: "accept") }
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("已确认入账 \(yuan(tx.amount))")
    }

    private func confirmProduct(_ item: PendingReviewItem, merchant: String, note: String) {
        if let txId = item.txId, let tx = ledgerStore.txs.first(where: { $0.id == txId }) {
            ledgerStore.update(
                id: tx.id,
                type: tx.type,
                amountCents: tx.amountCents,
                category: tx.category,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                merchant: merchant.trimmingCharacters(in: .whitespacesAndNewlines),
                date: tx.date
            )
            ServerSync.sync(store: ledgerStore)
        }
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("已确认商品")
    }

    private func dismissServerCandidate(_ item: PendingReviewItem) {
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        if let sid = item.serverCandidateId {
            Task { await diaryStore.resolveXiaoerCandidate(id: sid, action: "dismiss") }
        }
        showToast("已忽略", tone: .secondary, kind: .info)
    }

    private func refreshQueueCounts() {
        queueCounts = ScreenshotQueue.counts()
        if let error = ScreenshotQueue.shared.persistenceError ?? reviewStore.persistenceError {
            showToast(error, tone: .orange, kind: .warning)
        }
    }

    private func retryScreenshotItem(_ item: PendingReviewItem) {
        guard let jobId = item.queueJobId, !retryingJobIds.contains(jobId) else { return }
        if AIModeStore.current == .saver && !AIParser.hasDeepSeekAPIKey {
            showToast("省钱模式未配置 DeepSeek Key，请先填写或切换模式", tone: .orange, kind: .warning)
            return
        }
        retryingJobIds.insert(jobId)
        Task {
            let result = await ScreenshotQueueProcessor.retrySingle(jobId: jobId)
            await MainActor.run {
                retryingJobIds.remove(jobId)
                refreshQueueCounts()
                if result.deferredForIdle {
                    showToast("省钱模式仅在充电+Wi-Fi 闲时用 DeepSeek 补解析；可切换模式立即重试", tone: .orange, kind: .warning)
                } else if !result.ok {
                    showToast(ScreenshotQueue.shared.persistenceError ?? reviewStore.persistenceError ?? "本次处理未完成，数据已保留，请重试", tone: .orange, kind: .warning)
                } else if reviewStore.screenshotFailedItems.contains(where: { $0.id == item.id }) {
                    showToast(result.ok ? "暂未完成，请核对或稍后重试" : "本次解析未成功，已保留在待确认队列", tone: .orange, kind: .warning)
                } else {
                    showToast("已重新解析并处理完成", tone: .green, kind: .success)
                }
            }
        }
    }

    private func retryAllScreenshotJobs() {
        guard !isRetryingAllQueue else { return }
        let mode = AIModeStore.current
        if mode == .saver && !AIParser.hasDeepSeekAPIKey {
            showToast("省钱模式未配置 DeepSeek Key，请先填写或切换模式", tone: .orange, kind: .warning)
            return
        }
        isRetryingAllQueue = true
        Task {
            let result = await ScreenshotQueueProcessor.retryAllNow()
            await MainActor.run {
                isRetryingAllQueue = false
                refreshQueueCounts()
                if let error = ScreenshotQueue.shared.persistenceError ?? reviewStore.persistenceError {
                    showToast(error, tone: .orange, kind: .warning)
                } else if result.deferredForIdle {
                    showToast("省钱模式仅在充电+Wi-Fi 闲时用 DeepSeek 补解析；可切换模式立即重试", tone: .orange, kind: .warning)
                } else if !result.succeededAll {
                    showToast("截图处理未完成，数据已保留，请重试", tone: .orange, kind: .warning)
                } else if result.requeued == 0 {
                    showToast("没有待重试的截图任务", tone: .secondary, kind: .info)
                } else if result.succeededAll && result.remainingPending == 0 {
                    showToast("已重试 \(result.requeued) 笔截图任务", tone: .green, kind: .success)
                } else {
                    showToast("已触发重试 \(result.requeued) 笔，仍有 \(result.remainingPending) 笔待处理", tone: .orange, kind: .warning)
                }
            }
        }
    }

    private func confirmScreenshotPending(
        _ item: PendingReviewItem,
        txType: TxType,
        amountCents: Int,
        category: String,
        merchant: String,
        note: String,
        date: Date
    ) {
        guard amountCents > 0 else { return }
        let jobId = item.queueJobId
        let existingLinkedTxId = jobId.flatMap { ScreenshotQueue.shared.job(id: $0)?.linkedTxId }
        let finalTxId = existingLinkedTxId ?? jobId ?? UUID()
        let normCat = CategorySystem.normalize(category, type: txType)
        let cleanedMerchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let tx = Tx(
            id: finalTxId,
            type: txType,
            amountCents: amountCents,
            category: normCat,
            note: cleanedNote,
            merchant: cleanedMerchant,
            platform: item.platform ?? "",
            date: date,
            source: "screenshot"
        )
        let addResult = ledgerStore.addWithResult(tx)
        guard addResult != .persistenceFailed else {
            showToast("账本保存失败，请重试", tone: .blue, kind: .info)
            return
        }
        if addResult == .added && !item.blocksRuleLearning && !cleanedMerchant.isEmpty && normCat != "其他" {
            _ = ruleStore.confirmRule(
                merchant: cleanedMerchant,
                content: cleanedNote,
                type: txType,
                category: normCat
            )
        }
        if let jobId {
            if addResult == .duplicateContent {
                guard ScreenshotQueue.markSkippedDuplicate(id: jobId, txId: nil, outcome: "manual_dup") else {
                    showToast("账单已保存，截图队列保存失败，请重试收尾", tone: .orange, kind: .warning)
                    return
                }
            } else {
                guard ScreenshotQueue.markSucceeded(id: jobId, txId: tx.id, outcome: "user_confirmed") else {
                    showToast("账单已保存，截图队列保存失败，请重试收尾", tone: .orange, kind: .warning)
                    return
                }
            }
        }
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        refreshQueueCounts()
        ServerSync.sync(store: ledgerStore)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if addResult == .duplicateContent {
            showToast("3 分钟内已有相同账单，已收尾队列项", tone: .blue, kind: .info)
        } else {
            showToast("已确认入账 \(yuan(tx.amount))")
        }
    }

    private func confirmScreenshotManual(
        _ item: PendingReviewItem,
        amountCents: Int,
        category: String,
        merchant: String,
        note: String,
        date: Date
    ) {
        guard amountCents > 0 else { return }
        let jobId = item.queueJobId
        let existingLinkedTxId = jobId.flatMap { ScreenshotQueue.shared.job(id: $0)?.linkedTxId }
        let finalTxId = existingLinkedTxId ?? jobId ?? UUID()
        let tx = Tx(
            id: finalTxId,
            type: item.txType,
            amountCents: amountCents,
            category: CategorySystem.normalize(category, type: item.txType),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            merchant: merchant.trimmingCharacters(in: .whitespacesAndNewlines),
            platform: "",
            date: date,
            source: "screenshot"
        )
        let addResult = ledgerStore.addWithResult(tx)
        guard addResult != .persistenceFailed else {
            showToast("账本保存失败，请重试", tone: .blue, kind: .info)
            return
        }
        if let jobId {
            if addResult == .duplicateContent {
                guard ScreenshotQueue.markSkippedDuplicate(id: jobId, txId: nil, outcome: "manual_dup") else {
                    showToast("账单已保存，截图队列保存失败，请重试收尾", tone: .orange, kind: .warning)
                    return
                }
            } else {
                guard ScreenshotQueue.markSucceeded(id: jobId, txId: tx.id, outcome: "manual_confirmed") else {
                    showToast("账单已保存，截图队列保存失败，请重试收尾", tone: .orange, kind: .warning)
                    return
                }
            }
        }
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        refreshQueueCounts()
        ServerSync.sync(store: ledgerStore)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if addResult == .duplicateContent {
            showToast("3 分钟内已有相同账单，已收尾队列项", tone: .blue, kind: .info)
        } else {
            showToast("已入账 \(yuan(tx.amount))，队列项已收尾")
        }
    }

    private func dismissScreenshotFailure(_ item: PendingReviewItem) {
        if let jobId = item.queueJobId {
            guard ScreenshotQueue.markAbandoned(id: jobId) else {
                showToast("截图队列保存失败，请重试", tone: .orange, kind: .warning)
                return
            }
        }
        guard reviewStore.remove(id: item.id) else {
            showToast(reviewStore.persistenceError ?? "队列保存失败，请重试", tone: .orange, kind: .warning)
            return
        }
        refreshQueueCounts()
        showToast("已忽略", tone: .secondary, kind: .info)
    }

    private func handleSheetAction(item: PendingReviewItem, action: PendingItemSheetAction) -> Bool {
        switch action {
        case .confirmCategory(let cat):
            confirmClassification(item, chosenCategory: cat)
        case .confirmContextNote(let note):
            acceptContextNote(item, finalNote: note)
        case .confirmMissedExpense(let cents, let cat, let merchant, let note):
            acceptMissedExpense(item, amountCents: cents, category: cat, merchant: merchant, note: note)
        case .confirmProduct(let merchant, let note):
            confirmProduct(item, merchant: merchant, note: note)
        case .confirmScreenshotPending(let txType, let cents, let cat, let merchant, let note, let date):
            confirmScreenshotPending(item, txType: txType, amountCents: cents, category: cat, merchant: merchant, note: note, date: date)
        case .confirmScreenshotManual(let cents, let cat, let merchant, let note, let date):
            confirmScreenshotManual(item, amountCents: cents, category: cat, merchant: merchant, note: note, date: date)
        }
        return !reviewStore.items.contains(where: { $0.id == item.id })
    }
}

private enum PendingItemSheetAction {
    case confirmCategory(String)
    case confirmContextNote(String)
    case confirmMissedExpense(amountCents: Int, category: String, merchant: String, note: String)
    case confirmProduct(merchant: String, note: String)
    case confirmScreenshotPending(txType: TxType, amountCents: Int, category: String, merchant: String, note: String, date: Date)
    case confirmScreenshotManual(amountCents: Int, category: String, merchant: String, note: String, date: Date)
}

private struct PendingItemEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: PendingReviewItem
    let onAction: (PendingItemSheetAction) -> Bool
    @ObservedObject private var reviewStore = PendingReviewStore.shared
    @State private var saveError: String?

    @State private var selectedCategory: String
    @State private var selectedType: TxType
    @State private var noteText: String
    @State private var merchantText: String
    @State private var amountText: String
    @State private var txDate: Date
    private enum Field: Hashable { case contextNote, amount, merchant, note }
    @FocusState private var focusedField: Field?

    init(item: PendingReviewItem, onAction: @escaping (PendingItemSheetAction) -> Bool) {
        self.item = item
        self.onAction = onAction
        _selectedCategory = State(initialValue: item.suggestedCategory)
        _selectedType = State(initialValue: item.txType)
        _noteText = State(initialValue: item.kind == .xiaoerContextNote ? item.suggestedNote : (item.kind == .productPending ? "" : item.note))
        _merchantText = State(initialValue: item.merchant)
        _amountText = State(initialValue: item.amountCents > 0 ? String(format: "%.2f", Double(item.amountCents) / 100.0) : "")
        _txDate = State(initialValue: item.eventTime)
    }

    private var parsedCents: Int? {
        let cleaned = amountText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "")
        guard let v = Double(cleaned), v.isFinite, v > 0 else { return nil }
        return Int((v * 100).rounded())
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                switch item.kind {
                case .classification, .historicalOther:
                    Section {
                        LabeledContent("商户", value: item.merchant.isEmpty ? "（未填）" : item.merchant)
                        LabeledContent("金额", value: yuan(Double(item.amountCents) / 100.0))
                        if !item.note.isEmpty {
                            LabeledContent("备注", value: item.note)
                        }
                    }
                    Section("选择正确分类") {
                        CompactCategorySelector(selection: $selectedCategory, type: item.txType, maxQuickCount: 7)
                    }
                    if item.blocksRuleLearning {
                        Section {
                            Text("该条目命中平台名/错位样本保护，只更新本笔，不生成商户规则。")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }

                case .productPending:
                    Section {
                        Text("商品没识别到，大字暂用商户名占位。填实际商品后确认。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        LabeledContent("金额", value: yuan(Double(item.amountCents) / 100.0))
                        LabeledContent("分类", value: item.suggestedCategory)
                    }
                    Section("商品与商户") {
                        TextField("商品（流水大字，如肉蟹煲、盒饭）", text: $noteText)
                            .focused($focusedField, equals: .note)
                            .id(Field.note)
                        TextField("商户/平台（小字）", text: $merchantText)
                            .focused($focusedField, equals: .merchant)
                            .id(Field.merchant)
                    }

                case .screenshotPendingConfirm:
                    Section("核对 AI 识别结果") {
                        Picker("类型", selection: $selectedType) {
                            ForEach(TxType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        HStack {
                            Text("¥")
                            TextField("金额", text: $amountText)
                                .keyboardType(.decimalPad)
                                .font(.title3.bold())
                                .focused($focusedField, equals: .amount)
                        }
                        .id(Field.amount)
                        CompactCategoryPickerRow(selection: $selectedCategory, type: selectedType)
                        TextField("商品（流水大字，如盒饭、猫粮）", text: $noteText)
                            .focused($focusedField, equals: .note)
                            .id(Field.note)
                        TextField("商户/平台（小字）", text: $merchantText)
                            .focused($focusedField, equals: .merchant)
                            .id(Field.merchant)
                        DatePicker("交易时间", selection: $txDate)
                    }

                case .screenshotParseFailed:
                    Section("失败原因与原文") {
                        Text(item.reason.isEmpty ? "AI 解析未成功，请核对后手工入账" : item.reason)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        if let ocr = item.ocrText, !ocr.isEmpty {
                            DisclosureGroup("查看 OCR 原文") {
                                Text(ocr)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.caption.weight(.medium))
                        }
                    }
                    Section("核对入账信息") {
                        HStack {
                            Text("¥")
                            TextField("金额", text: $amountText)
                                .keyboardType(.decimalPad)
                                .font(.title3.bold())
                                .focused($focusedField, equals: .amount)
                        }
                        .id(Field.amount)
                        CompactCategoryPickerRow(selection: $selectedCategory, type: item.txType)
                        TextField("商品（流水大字，可选）", text: $noteText)
                            .focused($focusedField, equals: .note)
                            .id(Field.note)
                        TextField("商户/平台（小字，可选）", text: $merchantText)
                            .focused($focusedField, equals: .merchant)
                            .id(Field.merchant)
                        DatePicker("交易时间", selection: $txDate)
                    }

                case .xiaoerContextNote:
                    if !item.attributionVerified {
                        Section {
                            Text(item.attributionWarning.isEmpty ? "出处未经归属确认（小耳说话人未校准）" : item.attributionWarning)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    Section("编辑要补充的备注") {
                        TextField("备注内容", text: $noteText)
                            .focused($focusedField, equals: .contextNote)
                            .id(Field.contextNote)
                    }

                case .xiaoerMissedExpense:
                    Section {
                        Text(item.attributionWarning.isEmpty ? "出处未经归属确认（小耳声纹未校准，确认后才会入账）" : item.attributionWarning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        if !item.evidenceSnippet.isEmpty {
                            Text(item.evidenceSnippet)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section("确认入账信息") {
                        HStack {
                            Text("¥")
                            TextField("金额", text: $amountText)
                                .keyboardType(.decimalPad)
                                .font(.title3.bold())
                                .focused($focusedField, equals: .amount)
                        }
                        .id(Field.amount)
                        CompactCategoryPickerRow(selection: $selectedCategory, type: .expense)
                        TextField("商品（流水大字，可选）", text: $noteText)
                            .focused($focusedField, equals: .note)
                            .id(Field.note)
                        TextField("商户/平台（小字，可选）", text: $merchantText)
                            .focused($focusedField, equals: .merchant)
                            .id(Field.merchant)
                    }
                }
            }
            .background(KeyboardDismissOnTap())
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: focusedField) { _, field in
                guard let field else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(field, anchor: .center)
                    }
                }
            }
            }
            .alert("保存失败", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("好") { saveError = nil }
            } message: { Text(saveError ?? "请重试") }
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmLabel) {
                        dismissKeyboard()
                        var saved = false
                        switch item.kind {
                        case .classification, .historicalOther:
                            saved = onAction(.confirmCategory(selectedCategory))
                        case .productPending:
                            saved = onAction(.confirmProduct(merchant: merchantText, note: noteText))
                        case .xiaoerContextNote:
                            saved = onAction(.confirmContextNote(noteText))
                        case .xiaoerMissedExpense:
                            if let cents = parsedCents {
                                saved = onAction(.confirmMissedExpense(
                                    amountCents: cents,
                                    category: selectedCategory,
                                    merchant: merchantText,
                                    note: noteText
                                ))
                            }
                        case .screenshotPendingConfirm:
                            if let cents = parsedCents {
                                saved = onAction(.confirmScreenshotPending(
                                    txType: selectedType,
                                    amountCents: cents,
                                    category: selectedCategory,
                                    merchant: merchantText,
                                    note: noteText,
                                    date: txDate
                                ))
                            }
                        case .screenshotParseFailed:
                            if let cents = parsedCents {
                                saved = onAction(.confirmScreenshotManual(
                                    amountCents: cents,
                                    category: selectedCategory,
                                    merchant: merchantText,
                                    note: noteText,
                                    date: txDate
                                ))
                            }
                        }
                        if saved { dismiss() }
                        else { saveError = reviewStore.persistenceError ?? ScreenshotQueue.shared.persistenceError ?? "保存失败，内容已保留，请重试" }
                    }
                    .disabled(confirmDisabled)
                }
            }
        }
    }

    private var sheetTitle: String {
        switch item.kind {
        case .classification, .historicalOther: return "修改分类并学习规则"
        case .productPending: return "确认商品"
        case .screenshotPendingConfirm: return "核对并确认入账"
        case .screenshotParseFailed: return "核对截图并入账"
        case .xiaoerContextNote: return "编辑消费备注候选"
        case .xiaoerMissedExpense: return "确认漏记候选"
        }
    }

    private var confirmLabel: String {
        switch item.kind {
        case .screenshotPendingConfirm: return "确认入账"
        case .xiaoerMissedExpense, .screenshotParseFailed: return "入账"
        default: return "确认"
        }
    }

    private var confirmDisabled: Bool {
        switch item.kind {
        case .classification, .historicalOther: return false
        case .productPending: return noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .xiaoerContextNote: return noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .xiaoerMissedExpense, .screenshotPendingConfirm, .screenshotParseFailed: return parsedCents == nil
        }
    }
}

// MARK: - Settings: Category Rules Management View

struct CategoryRulesView: View {
    @ObservedObject private var ruleStore = CategoryRuleStore.shared
    @State private var showReference = false

    @StateObject private var learning = CategoryLearningCoordinator.shared

    var body: some View {
        let active = ruleStore.activeRules
        let old = ruleStore.supersededRules

        List {
            Section {
                Toggle("AI 自动归纳分类", isOn: $learning.enabled)
                Text("样本 \(learning.sampleCount) 笔 · 待学习 \(learning.pendingGroupCount) 组")
                    .font(.caption).foregroundStyle(.secondary)
                Text("已启用自动规则 \(active.filter { $0.origin == "ai" }.count) 条 · 规则匹配 \(ruleStore.rules.reduce(0) { $0 + $1.hitCount }) 次")
                    .font(.caption).foregroundStyle(.secondary)
                Text(learning.status).font(.caption).foregroundStyle(.secondary)
                ForEach(learning.waitingReasons, id: \.self) { reason in
                    Text(reason).font(.caption2).foregroundStyle(.secondary)
                }
                if let error = ruleStore.persistenceError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Button { Task { await learning.learn(retry: true) } } label: {
                    if learning.isLearning { Label("正在学习…", systemImage: "sparkles") }
                    else { Label("立即学习", systemImage: "sparkles") }
                }.disabled(!learning.enabled || learning.isLearning)
            } header: {
                Text("AI 自动学习")
            } footer: {
                Text("手动改分类立即在本机记忆，无需联网。自动截图需至少三笔独立一致样本；两笔已确认样本也可归纳。规则命中不重复训练，省钱模式只暂停 AI 归纳。")
            }

            Section {
                if active.isEmpty {
                    Text("还没有已确认规则。待确认队列中确认或修改分类后会自动生成，命中后不再调用 AI。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(active) { rule in
                        HStack(spacing: 10) {
                            CategoryIconBadge(category: rule.category, type: rule.type, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(rule.pattern)
                                        .font(.subheadline.weight(.semibold))
                                    if rule.mealTimeSplit {
                                        Text("分餐次")
                                            .font(.caption2.weight(.medium))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.14), in: Capsule())
                                            .foregroundStyle(.orange)
                                    }
                                }
                                if rule.origin == "ai" {
                                    Text("AI 学习 · \(rule.evidenceCount ?? 0) 笔确认样本")
                                        .font(.caption2).foregroundStyle(AppGlassTheme.centerAccent)
                                }
                                Text("\(rule.category) · 命中 \(rule.hitCount) 次")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(rule.updatedAt, format: .dateTime.month().day())
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .swipeActions {
                            Button { ruleStore.setActive(id: rule.id, active: false) } label: { Label("停用", systemImage: "pause.circle") }
                                .tint(.orange)
                            Button(role: .destructive) {
                                ruleStore.delete(id: rule.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("已生效规则（\(active.count)）")
            }

            if !old.isEmpty {
                Section("已停用或被替换的规则") {
                    ForEach(old) { rule in
                        HStack(spacing: 10) {
                            CategoryIconBadge(category: rule.category, type: rule.type, size: 28)
                                .opacity(0.45)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern)
                                    .font(.subheadline)
                                    .strikethrough()
                                    .foregroundStyle(.secondary)
                                Text("原分类：\(rule.category)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                        }
                        .swipeActions {
                            Button { ruleStore.setActive(id: rule.id, active: true) } label: {
                                Label("启用", systemImage: "play.circle")
                            }.tint(AppGlassTheme.centerAccent)
                            Button(role: .destructive) {
                                ruleStore.delete(id: rule.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            Section("内置策略与参考候选（只读）") {
                DisclosureGroup("查看超市 / 平台 / 预置候选说明", isExpanded: $showReference) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("• 超市一律记「购物」（不进待确认）：\(CategoryResolver.supermarketKeywords.prefix(8).joined(separator: "、"))等。")
                        Text("• 平台名不生成规则、改看订单内容：美团、支付宝、微信、抖音商家、淘宝、京东等。")
                        Text("• 已禁学错位样本：支付宝学生认证、iPhone签名证书、示例错位商户。")
                        Text("• 餐饮商户按时段分餐次：早于 10 点早餐、11–14 点午餐、17–21 点晚餐，其余时段进待确认。")
                        Text("• 高置信参考候选共 \(CategoryResolver.presetCandidates.count) 条（不自动写入已生效规则）。")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.insetGrouped)
        .appGlassListCanvas()
        .navigationTitle("分类规则管理")
        .navigationBarTitleDisplayMode(.inline)
        .floatingTabBarScrollClearance()
    }
}
