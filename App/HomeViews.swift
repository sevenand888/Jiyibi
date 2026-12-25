import SwiftUI
import Charts
import PhotosUI
import UIKit

// MARK: - Home: Clean Budget Card + Pending Banner + Recent List

struct HomeView: View {
    @EnvironmentObject var store: LedgerStore
    @EnvironmentObject var diaryStore: DiaryStore
    @ObservedObject private var reviewStore = PendingReviewStore.shared

    @State private var cycleOffset = 0
    @State private var editing: Tx?
    @State private var isRefreshing = false
    @StateObject private var refreshToast = AppToastController()

    var body: some View {
        let range = store.cycleRange(offset: cycleOffset)
        let cycle = store.txsInCycle(offset: cycleOffset)
        let expense = store.sum(cycle, type: .expense)
        let income = store.sum(cycle, type: .income)
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let remainingDays = max(1, (cal.dateComponents([.day], from: todayStart, to: range.end).day ?? 0) + 1)

        NavigationStack {
            List {
                // 1) Top: ONLY the Budget Card (no top AI bookkeeping bar, no category budgets)
                Section {
                    budgetCard(
                        range: range,
                        expense: expense,
                        income: income,
                        remainingDays: remainingDays
                    )
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                }

                // 2) Pending confirmation banner (completely hidden when queue is empty)
                if reviewStore.totalCount > 0 {
                    Section {
                        NavigationLink {
                            PendingQueueView()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "checklist.unchecked")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .frame(width: 28, height: 28)
                                    .background(Color.orange.opacity(0.14), in: Circle())
                                Text(reviewStore.bannerText)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                    }
                    .appGlassRowBackground(tint: .orange, opacity: 0.10)
                }

                // 3) Recent transactions
                Section {
                    NavigationLink {
                        TxListView()
                    } label: {
                        HStack {
                            Text("全部流水")
                                .font(.subheadline.weight(.semibold))
                            Spacer(minLength: 8)
                            Text("\(store.txs.count) 笔")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .appGlassRowBackground()
                    let previewList = cycleOffset == 0 ? Array(store.txs.prefix(12)) : Array(cycle.prefix(20))
                    if previewList.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "tray")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                            Text(cycleOffset == 0 ? "还没有记录，点下方 + 开始" : "这个周期还没有记录")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                        .appGlassRowBackground()
                    }
                    ForEach(previewList) { tx in
                        TxRow(tx: tx)
                            .contentShape(Rectangle())
                            .onTapGesture { editing = tx }
                            .swipeActions {
                                Button(role: .destructive) {
                                    if !store.delete(tx) {
                                        showRefreshToast(store.persistenceError ?? "删除失败，请重试", tone: .red, kind: .error)
                                    }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            .appGlassRowBackground()
                    }
                } header: {
                    Text(cycleOffset == 0 ? "最近流水" : "本周期流水")
                }
            }
            .listStyle(.insetGrouped)
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
            .scrollDismissesKeyboard(.interactively)
            .background(KeyboardDismissOnTap())
            .refreshable {
                await performRefresh()
            }
            .navigationTitle("记一笔")
            .sheet(item: $editing) { tx in
                EditTxView(tx: tx)
            }
            .overlay(alignment: .bottom) {
                if !refreshToast.message.isEmpty {
                    Text(refreshToast.message)
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .appGlassToast(tint: refreshToast.tint)
                        .padding(.horizontal, 20)
                        .padding(.bottom, CenterPlusTabBarMetrics.toastBottomPadding)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .toastDismissGestures(direction: .down) { refreshToast.clear() }
                }
            }
            .animation(.spring(duration: 0.25), value: refreshToast.message)
            .onChange(of: store.pendingEditId) { _, id in
                if let id, let tx = store.txs.first(where: { $0.id == id }) {
                    diaryStore.selectedMainTab = 0
                    editing = tx
                    store.pendingEditId = nil
                }
            }
        }
    }

    private func showRefreshToast(_ msg: String, tone: Color, kind: AppToastKind) {
        refreshToast.show(msg, kind: kind, tint: tone)
    }

    /// Pull-to-refresh: runs existing serial ServerSync (never clears local unsynced records,
    /// prevents re-entrant concurrent pushes) and then drains queued screenshots if any are pending.
    @MainActor
    private func performRefresh() async {
        guard !isRefreshing else { return }
        if store.isSyncing {
            showRefreshToast("正在同步中，请稍等", tone: AppGlassTheme.centerAccent, kind: .info)
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        let syncResult = await ServerSync.syncAsync(store: store)
        let beforePending = ScreenshotQueue.counts().pending
        let hadQueuePending = beforePending > 0
        var afterPending = beforePending
        if hadQueuePending {
            _ = await ScreenshotQueueProcessor.processAllProtected(trigger: .pullToRefresh)
            afterPending = ScreenshotQueue.counts().pending
        }

        if syncResult.ok {
            if hadQueuePending {
                let processed = max(0, beforePending - afterPending)
                let suffix: String
                if processed > 0 && afterPending == 0 {
                    suffix = " · 已补跑 \(processed) 笔截图"
                } else if AIModeStore.current == .saver && afterPending > 0 {
                    suffix = " · 截图待充电+Wi-Fi 闲时补解析"
                } else if afterPending > 0 {
                    suffix = " · 截图队列仍有 \(afterPending) 笔待重试"
                } else {
                    suffix = " · 已补跑截图队列"
                }
                showRefreshToast(syncResult.message + suffix, tone: .green, kind: .success)
            } else {
                showRefreshToast(syncResult.message, tone: .green, kind: .success)
            }
        } else {
            let suffix = hadQueuePending ? "（已顺带检查截图队列）" : ""
            showRefreshToast(syncResult.message + suffix, tone: .red, kind: .error)
        }
    }

    @ViewBuilder
    private func budgetCard(range: (start: Date, end: Date), expense: Double, income: Double, remainingDays: Int) -> some View {
        let hasBudget = store.budgetYuan > 0
        let remaining = store.budgetYuan - expense
        let isOver = hasBudget && remaining < 0
        let ratio = hasBudget ? min(max(expense / store.budgetYuan, 0), 1) : 0
        let todayAllowance = hasBudget ? (remaining / Double(remainingDays)) : 0

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button { cycleOffset -= 1 } label: {
                    Image(systemName: "chevron.left.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("上一周期")

                Text("\(shortDate(range.start)) – \(shortDate(range.end))")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Button { if cycleOffset < 0 { cycleOffset += 1 } } label: {
                    Image(systemName: "chevron.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(cycleOffset < 0 ? Color.secondary : Color.secondary.opacity(0.25))
                        .frame(minWidth: 36, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(cycleOffset >= 0)
                .accessibilityLabel("下一周期")

                Spacer()

                if cycleOffset != 0 {
                    Button("回本周期") { cycleOffset = 0 }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                } else if store.isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("同步中")
                } else if store.unsyncedCount > 0 {
                    Label("\(store.unsyncedCount)", systemImage: "icloud.slash")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.orange)
                        .accessibilityLabel("待同步 \(store.unsyncedCount) 笔")
                }
            }

            if hasBudget {
                VStack(alignment: .leading, spacing: 4) {
                    Text(cycleOffset == 0 ? "本周期剩余" : "周期结余")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(signedYuan(remaining))
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isOver ? Color.red : Color.primary)
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                }

                if cycleOffset == 0 {
                    Text("今天还能花 \(signedYuan(todayAllowance)) · 还剩 \(remainingDays) 天")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(isOver ? Color.red : Color.secondary)
                }

                ProgressView(value: ratio)
                    .tint(isOver ? Color.red : (ratio > 0.8 ? Color.orange : Color.accentColor))
                    .scaleEffect(x: 1, y: 1.35, anchor: .center)

                HStack {
                    Text("已花 \(yuan(expense)) / 预算 \(yuan(store.budgetYuan))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if income > 0 {
                        Text("收 \(yuan(income))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.green)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("本周期已花 \(yuan(expense))")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    HStack {
                        Text("未设预算，去设置填写周期预算")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("去设置") {
                            diaryStore.selectedMainTab = 3
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassCard(cornerRadius: 22, padding: 16)
    }
}

// MARK: - Voice Bookkeeping Sheet (Launched from Center Raised "+" Menu)

struct VoiceBookkeepingSheet: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @ObservedObject private var modeStore = AIModeStore.shared
    @Environment(\.dismiss) private var dismiss

    @StateObject private var voice = VoiceHoldController()
    @State private var showPermissionAlert = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer(minLength: 10)

                VStack(spacing: 8) {
                    Text(modeStore.mode == .saver ? "省钱模式 · 离线语音记账" : "语音记账")
                        .font(.title3.bold())
                    Text(modeStore.mode == .saver
                         ? "使用苹果本机离线识别 + 本地解析，不调用云端 AI"
                         : "说完自动转写并弹出确认卡，不会直接入账")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)

                if diaryStore.homeIsProcessing {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(modeStore.mode == .saver ? "正在离线转写与解析…" : "正在识别并生成确认卡…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 20)
                } else if let pending = diaryStore.homePendingAudio {
                    PendingAudioRetryBanner(
                        pending: pending,
                        onRetry: { diaryStore.retryHomePendingAudio() },
                        onDiscard: { diaryStore.discardHomePendingAudio() }
                    )
                    .padding(.horizontal, 20)
                } else if let err = diaryStore.homeErrorMessage, !err.isEmpty {
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                VoiceMicButton(
                    controller: voice,
                    isDisabled: diaryStore.homeIsProcessing,
                    size: 76,
                    hitSize: 92,
                    hideVisuals: voice.isUIActive,
                    keepVisibleWhenMicToggle: true
                )
                .frame(maxWidth: .infinity, minHeight: 96)
                .padding(.horizontal, 20)

                if voice.isUIActive {
                    DiaryRecordingBar(
                        controller: voice,
                        barHeight: 44,
                        micToggleStopLeading: false,
                        showMicToggleStopButton: false
                    )
                    .padding(.horizontal, 24)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                if let tip = voice.transientTip, !tip.isEmpty {
                    Text(tip)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .appGlassControl(in: Capsule(), material: .regular, interactive: false)
                        .transition(.opacity)
                }

                Text(voiceHintText)
                    .font(.caption)
                    .foregroundStyle(voice.state == .willCancel ? Color.red : (voice.state == .lockedPaused ? Color.orange : .secondary))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { AppGlassTheme.canvasBackground }
            .navigationTitle("语音记账")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        voice.handleDisappear()
                        dismiss()
                    }
                }
            }
            .onAppear {
                voice.configure(
                    beforeStart: {
                        diaryStore.homeErrorMessage = nil
                        return true
                    },
                    onClipReady: { clip in diaryStore.processHomeQuickAudio(clip) },
                    onPermissionDenied: { showPermissionAlert = true },
                    onError: { msg in diaryStore.homeErrorMessage = msg }
                )
            }
            .onDisappear {
                voice.handleDisappear()
            }
            .onChange(of: diaryStore.homePendingBill != nil) { _, hasBill in
                if hasBill { dismiss() }
            }
            .alert("需要麦克风权限", isPresented: $showPermissionAlert) {
                Button("去设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("好", role: .cancel) {}
            } message: {
                Text(DiaryRecorderError.permissionDenied.localizedDescription)
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var voiceHintText: String {
        switch voice.state {
        case .idle, .pressing:
            return "点一下开始持续录音，再点一下结束并转写"
        case .recording:
            return "正在录音，再点结束并转写"
        case .willCancel:
            return "松开丢弃本次录音，滑回恢复"
        case .locked:
            return "持续录音中，再点红色按钮结束并转写，或点「取消」"
        case .lockedPaused:
            return "录音已暂停保留，点上方按钮发送或点「取消」"
        }
    }
}

struct PendingBox: Identifiable {
    let id = UUID()
    var bill: ParsedBill
    var aiWarning: String? = nil
    var asrFallbackNotice: String? = nil
}

struct TxRow: View {
    let tx: Tx
    var body: some View {
        HStack(spacing: 12) {
            CategoryIconBadge(category: tx.category, type: tx.type, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(tx.displayTitle)
                        .lineLimit(1)
                    if tx.synced != true {
                        Image(systemName: "icloud.slash")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Text(tx.displaySubtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text((tx.type == .expense ? "-" : "+") + yuan(tx.amount))
                    .foregroundStyle(tx.type == .expense ? Color.primary : Color.green)
                    .fontWeight(.semibold)
                Text(tx.date, format: .dateTime.month().day().hour().minute())
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
