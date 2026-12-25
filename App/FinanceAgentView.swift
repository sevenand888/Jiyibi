import SwiftUI
import UIKit

// MARK: - Finance Agent Client (Server LLM + finance-only tools + shared 20MB OSS breaker)
// Strictly NEVER reads diary_entries or daily_digests.

struct FinanceAgentTxPayload: Codable, Sendable {
    var id: String
    var dayKey: String
    var txTime: Int64
    var type: String
    var amountCents: Int
    var category: String
    var merchant: String
    var note: String
    var platform: String
    var source: String

    enum CodingKeys: String, CodingKey {
        case id
        case dayKey = "day_key"
        case txTime = "tx_time"
        case type
        case amountCents = "amount_cents"
        case category
        case merchant
        case note
        case platform
        case source
    }
}

struct FinanceAgentSnapshotPayload: Codable, Sendable {
    var cycleStart: String
    var cycleEnd: String
    var budgetYuan: Double
    var transactions: [FinanceAgentTxPayload]
    var totalTransactions: Int? = nil
    var includedTransactions: Int? = nil
    var truncated: Bool? = nil
    var snapshotAtMs: Int64? = nil
    var completeness: String? = nil
    var completeStartDay: String? = nil
    var completeEndDay: String? = nil
    var cycleExpenseCents: Int? = nil
    var cycleIncomeCents: Int? = nil
    var ledgerTimezone: String? = nil

    enum CodingKeys: String, CodingKey {
        case cycleStart = "cycle_start"
        case cycleEnd = "cycle_end"
        case budgetYuan = "budget_yuan"
        case transactions
        case totalTransactions = "total_transactions"
        case includedTransactions = "included_transactions"
        case truncated
        case snapshotAtMs = "snapshot_at_ms"
        case completeness
        case completeStartDay = "complete_start_day"
        case completeEndDay = "complete_end_day"
        case cycleExpenseCents = "cycle_expense_cents"
        case cycleIncomeCents = "cycle_income_cents"
        case ledgerTimezone = "ledger_timezone"
    }
}

struct FinanceAgentHistoryPayload: Codable, Sendable {
    var role: String
    var content: String
}

struct FinanceAgentAskRequest: Codable, Sendable {
    var question: String
    var history: [FinanceAgentHistoryPayload]
    var ledgerSnapshot: FinanceAgentSnapshotPayload
    var allowOSS: Bool?
    var budgetSec: Int?

    enum CodingKeys: String, CodingKey {
        case question
        case history
        case ledgerSnapshot = "ledger_snapshot"
        case allowOSS = "allow_oss"
        case budgetSec = "budget_sec"
    }
}

struct FinanceAgentAskResponse: Codable, Sendable {
    var ok: Bool
    var answer: String?
    var provider: String?
    var model: String?
    var toolRounds: Int?
    var toolCalls: Int64?
    var ossBytesRead: Int64?
    var toolsUsed: [String]?
    var error: String?
    var status: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case answer
        case provider
        case model
        case toolRounds = "tool_rounds"
        case toolCalls = "tool_calls"
        case ossBytesRead = "oss_bytes_read"
        case toolsUsed = "tools_used"
        case error
        case status
    }
}

enum FinanceAgentClient {
    static func buildSnapshotIfReadable(from store: LedgerStore) -> FinanceAgentSnapshotPayload? {
        guard store.canReadStorage else { return nil }
        return buildSnapshot(from: store)
    }

    static let snapshotLimit = 2000

    static func buildSnapshot(from store: LedgerStore, now: Date = Date()) -> FinanceAgentSnapshotPayload {
        let range = store.cycleRange(offset: 0)
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let startKey = formatter.string(from: range.start)
        let endKey = formatter.string(from: range.end)
        let cycleTransactions = store.txsInCycle(offset: 0)
        let expenseCents = cycleTransactions.filter { $0.type == .expense }.reduce(0) { $0 + $1.amountCents }
        let incomeCents = cycleTransactions.filter { $0.type == .income }.reduce(0) { $0 + $1.amountCents }
        // Stable tie-break by (tx_time DESC, id ASC) before truncating.
        let sorted = store.txs.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
        }
        let isTruncated = sorted.count > snapshotLimit
        let kept = Array(sorted.prefix(snapshotLimit))
        let completeness: String
        let completeStartDay: String?
        let completeEndDay: String?
        if isTruncated, let maxTx = kept.first, let lastKept = kept.last {
            let maxDay = formatter.string(from: maxTx.date)
            let lastKeptDay = formatter.string(from: lastKept.date)
            let firstDroppedDay = formatter.string(from: sorted[snapshotLimit].date)
            let candidateStart: String?
            if lastKeptDay == firstDroppedDay {
                if let nextDate = calendar.date(byAdding: .day, value: 1, to: sorted[snapshotLimit].date) {
                    candidateStart = formatter.string(from: nextDate)
                } else {
                    candidateStart = nil
                }
            } else {
                candidateStart = lastKeptDay
            }
            if let sDay = candidateStart, sDay <= maxDay {
                completeness = "partial"
                completeStartDay = sDay
                completeEndDay = maxDay
            } else {
                completeness = "unknown"
                completeStartDay = nil
                completeEndDay = nil
            }
        } else {
            completeness = "full_ledger"
            completeStartDay = nil
            completeEndDay = nil
        }

        let txs = kept.map { tx in
            FinanceAgentTxPayload(
                id: tx.id.uuidString.lowercased(),
                dayKey: formatter.string(from: tx.date),
                txTime: Int64((tx.date.timeIntervalSince1970 * 1000).rounded()),
                type: tx.type.rawValue,
                amountCents: tx.amountCents,
                category: tx.category,
                merchant: tx.merchant,
                note: tx.note,
                platform: tx.platform,
                source: tx.source
            )
        }
        return FinanceAgentSnapshotPayload(
            cycleStart: startKey,
            cycleEnd: endKey,
            budgetYuan: store.budgetYuan,
            transactions: txs,
            totalTransactions: store.txs.count,
            includedTransactions: txs.count,
            truncated: isTruncated,
            snapshotAtMs: Int64((now.timeIntervalSince1970 * 1000).rounded()),
            completeness: completeness,
            completeStartDay: completeStartDay,
            completeEndDay: completeEndDay,
            cycleExpenseCents: expenseCents,
            cycleIncomeCents: incomeCents,
            ledgerTimezone: calendar.timeZone.identifier
        )
    }

    static func ask(
        serverURL: String,
        token: String,
        question: String,
        history: [FinanceAgentHistoryPayload],
        snapshot: FinanceAgentSnapshotPayload,
        allowOSS: Bool = false
    ) async throws -> FinanceAgentAskResponse {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw DiarySyncError.missingToken }
        guard let url = DiarySyncClient.endpoint(baseURL: serverURL, path: "finance/ask") else {
            throw DiarySyncError.invalidURL
        }
        var req = URLRequest(url: url, timeoutInterval: TimeInterval(AIParser.requestTimeoutSeconds))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")

        let budgetSec = min(max(Int(AIParser.requestTimeoutSeconds) - 5, 10), 540)
        req.setValue("\(budgetSec)", forHTTPHeaderField: "X-Request-Budget-Sec")
        let payload = FinanceAgentAskRequest(
            question: question,
            history: history,
            ledgerSnapshot: snapshot,
            allowOSS: allowOSS ? true : nil,
            budgetSec: budgetSec
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let decoded = try? JSONDecoder().decode(FinanceAgentAskResponse.self, from: data) {
            if status == 200 || status == 502 {
                return decoded
            }
        }
        guard status == 200 else {
            throw DiarySyncError.httpError(status, String(data: data.prefix(200), encoding: .utf8) ?? "")
        }
        throw DiarySyncError.badResponse
    }
}

// MARK: - Finance Agent View

private struct FinanceChatItem: Identifiable {
    let id = UUID()
    let fromUser: Bool
    let text: String
    var metaNote: String? = nil
    var isError: Bool = false
}

struct FinanceAgentView: View {
    @EnvironmentObject var ledgerStore: LedgerStore
    @EnvironmentObject var diaryStore: DiaryStore
    @ObservedObject private var modeStore = AIModeStore.shared
    @Environment(\.dismiss) private var dismiss
    var showCloseButton: Bool = true

    @State private var messages: [FinanceChatItem] = []
    @State private var input = ""
    @State private var isLoading = false
    @State private var saverPromptFeature: String? = nil
    @State private var lastQuestion = ""
    @StateObject private var voice = VoiceHoldController()
    @State private var isTranscribingVoice = false
    @State private var pendingVoiceAudio: DiaryPendingAudio?
    @State private var showMicPermissionAlert = false
    @State private var asrFallbackBanner: String? = nil
    @State private var dismissedFallbackBanner: String? = nil
    @FocusState private var inputFocused: Bool
    @Namespace private var agentComposerNS

    private let suggestions = [
        "本周期餐饮·午餐和晚餐各花了多少？",
        "最近 7 天每天支出多少？",
        "按二级分类看看本周期 Top 5",
        "当前预算还剩多少，超支了吗？"
    ]

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if !diaryStore.hasConfiguredToken {
                                tokenWarningBar
                            }
                            if messages.isEmpty {
                                emptyState
                            } else {
                                ForEach(messages) { msg in
                                    bubble(msg).id(msg.id)
                                }
                            }
                            if isTranscribingVoice {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text(modeStore.mode == .saver ? "正在离线转写…" : "正在转写语音…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .appGlassSurface(cornerRadius: 16)
                                .id("voice-loading-row")
                            }
                            if isLoading {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("正在查询账目并分析…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .appGlassSurface(cornerRadius: 16)
                                .id("loading-row")
                            }
                        }
                        .padding(16)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: messages.count) { _, _ in
                        if let last = messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    .onChange(of: isTranscribingVoice) { _, transcribing in
                        if transcribing {
                            withAnimation { proxy.scrollTo("voice-loading-row", anchor: .bottom) }
                        }
                    }
                    .onChange(of: isLoading) { _, loading in
                        if loading {
                            withAnimation { proxy.scrollTo("loading-row", anchor: .bottom) }
                        }
                    }
                    .onChange(of: inputFocused) { _, focused in
                        if focused, let last = messages.last {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                            }
                        }
                    }

                    VStack(spacing: 8) {
                        if let banner = asrFallbackBanner, !banner.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text(banner)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Button("关闭") {
                                    dismissedFallbackBanner = asrFallbackBanner
                                    asrFallbackBanner = nil
                                }
                                    .font(.caption)
                                    .buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .appGlassSurface(cornerRadius: 14, tint: .orange, borderTint: .orange)
                            .padding(.horizontal, 12)
                            .opacity(voice.isUIActive ? 0 : 1)
                            .allowsHitTesting(!voice.isUIActive)
                            .accessibilityHidden(voice.isUIActive)
                        }

                        if let pending = pendingVoiceAudio {
                            PendingAudioRetryBanner(
                                pending: pending,
                                onRetry: { retryVoiceAudio() },
                                onDiscard: { discardVoiceAudio() }
                            )
                            .padding(.horizontal, 12)
                            .opacity(voice.isUIActive ? 0 : 1)
                            .allowsHitTesting(!voice.isUIActive)
                            .accessibilityHidden(voice.isUIActive)
                        }

                        HStack(alignment: .bottom, spacing: 8) {
                            VoiceMicButton(
                                controller: voice,
                                isDisabled: isLoading || isTranscribingVoice,
                                size: 40,
                                hitSize: 40,
                                hideVisuals: voice.isUIActive
                            )

                            ZStack {
                                if !voice.isUIActive {
                                    TextField("输入问题或按住说话", text: $input, axis: .vertical)
                                        .lineLimit(1...5)
                                        .font(.body)
                                        .focused($inputFocused)
                                        .submitLabel(.send)
                                        .onSubmit { send(input) }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 9)
                                        .frame(minHeight: 40)
                                        .background {
                                            Color.clear
                                                .appGlassControl(
                                                    in: RoundedRectangle(cornerRadius: 20, style: .continuous),
                                                    material: .regular,
                                                    interactive: true
                                                )
                                                .allowsHitTesting(false)
                                        }
                                } else {
                                    Color.clear
                                        .frame(height: 40)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .overlay {
                                HoldToSpeakInputOverlay(
                                    controller: voice,
                                    isEnabled: !inputFocused && !voice.isUIActive && input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                    isDisabled: isLoading || isTranscribingVoice
                                )
                            }

                            if !voice.isUIActive {
                                AppGlassGroup(spacing: 8) {
                                    Button {
                                        send(input)
                                    } label: {
                                        Image(systemName: "arrow.up")
                                            .font(.system(size: 16, weight: .bold))
                                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                                            .frame(width: 40, height: 40)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .appGlassControl(
                                        in: Circle(),
                                        tint: canSend ? AppGlassTheme.centerButtonTint : nil,
                                        tintOpacity: canSend ? 0.82 : nil,
                                        interactive: canSend,
                                        withShadow: canSend,
                                        shadowRadius: 6,
                                        shadowY: 2
                                    )
                                    .appGlassID("agent_send", in: agentComposerNS)
                                    .disabled(!canSend)
                                    .accessibilityLabel("发送问账")
                                }
                            }
                        }
                        .frame(minHeight: 48, alignment: .center)
                        .voiceComposerRecordingOverlay(
                            controller: voice,
                            barHeight: 48,
                            lockAlignment: .bottomLeading,
                            spacing: 8
                        )
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    }
                    .padding(.top, 6)
                }
            }
            .background { AppGlassTheme.canvasBackground }
            .background(KeyboardDismissOnTap())
            .navigationTitle("财务问账")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showCloseButton {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
                if !messages.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("清空") {
                            messages.removeAll()
                        }
                        .font(.subheadline)
                    }
                }
            }
            .aiSaverModeAlert(featureName: $saverPromptFeature) {
                if showCloseButton { dismiss() }
            }
            .onAppear {
                voice.configure(
                    beforeStart: {
                        if inputFocused {
                            inputFocused = false
                            dismissKeyboard()
                        }
                        guard modeStore.mode.allowsManualPureAI else {
                            saverPromptFeature = "财务 agent 问账"
                            return false
                        }
                        return true
                    },
                    onTapToFocus: { inputFocused = true },
                    onClipReady: { clip in processVoiceClip(clip) },
                    onPermissionDenied: { showMicPermissionAlert = true },
                    onError: { msg in messages.append(FinanceChatItem(fromUser: false, text: msg, isError: true)) }
                )
            }
            .onDisappear {
                voice.handleDisappear()
            }
            .alert("需要麦克风权限", isPresented: $showMicPermissionAlert) {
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
    }

    private func processVoiceClip(_ clip: DiaryRecordedClip) {
        isTranscribingVoice = true
        Task { await runVoiceASR(fileURL: clip.fileURL, durationSec: clip.durationSec, isRetry: false) }
    }

    private func retryVoiceAudio() {
        guard var pending = pendingVoiceAudio, !pending.isRetrying, !isTranscribingVoice else { return }
        pending.isRetrying = true
        pendingVoiceAudio = pending
        let fileURL = pending.fileURL
        let durationSec = pending.durationSec
        isTranscribingVoice = true
        Task { await runVoiceASR(fileURL: fileURL, durationSec: durationSec, isRetry: true) }
    }

    private func discardVoiceAudio() {
        if let pending = pendingVoiceAudio {
            DiaryRecorder.deleteFile(pending.fileURL)
            pendingVoiceAudio = nil
        }
    }

    private func runVoiceASR(fileURL: URL, durationSec: TimeInterval, isRetry: Bool) async {
        do {
            let asr = try await DiaryAI.transcribe(fileURL: fileURL)
            DiaryRecorder.deleteFile(fileURL)
            await MainActor.run {
                isTranscribingVoice = false
                if isRetry || pendingVoiceAudio?.fileURL == fileURL {
                    pendingVoiceAudio = nil
                }
                if let notice = asr.fallbackNotice, !notice.isEmpty {
                    if asrFallbackBanner != notice && dismissedFallbackBanner != notice {
                        asrFallbackBanner = notice
                    }
                    if let reason = asr.fallbackReason,
                       let title = asr.fallbackNotificationTitle,
                       let body = asr.fallbackNotificationBody,
                       ASRStatusStore.shared.shouldNotifyFallback(reason) {
                        Notifier.send(title: title, body: body)
                    }
                } else {
                    dismissedFallbackBanner = nil
                }
                let text = asr.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    send(text)
                }
            }
        } catch {
            let kept = isRetry ? fileURL : DiaryRecorder.persistForRetry(fileURL)
            await MainActor.run {
                isTranscribingVoice = false
                pendingVoiceAudio = DiaryPendingAudio(
                    fileURL: kept,
                    durationSec: durationSec,
                    errorMessage: error.localizedDescription,
                    isRetrying: false
                )
                if let err = error as? DiaryAIError,
                   case .asrFallbackFailed(let reason, _) = err,
                   ASRStatusStore.shared.shouldNotifyFallback(reason) {
                    Notifier.send(title: reason.notificationTitle, body: err.localizedDescription)
                }
            }
        }
    }

    private var canSend: Bool {
        !isLoading && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var tokenWarningBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text("未配置日记/问账服务器令牌")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("去设置") {
                if showCloseButton { dismiss() }
                AIModeStore.shared.openSettingsForAIMode()
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .appGlassSurface(cornerRadius: 14, tint: .orange, borderTint: .orange)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 8) {
                Image(systemName: "chart.bar.doc.horizontal")
                    .font(.system(size: 36))
                    .foregroundStyle(Color.accentColor.opacity(0.85))
                Text("只查财务，不读日记")
                    .font(.headline)
                Text("基于你的账目明细、预算与只读工具回答问账问题")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 20)
            .padding(.bottom, 6)

            Text("试试这样问")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            ForEach(suggestions, id: \.self) { q in
                Button {
                    send(q)
                } label: {
                    HStack {
                        Text(q)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .appGlassCard(cornerRadius: 16, padding: 0)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func bubble(_ msg: FinanceChatItem) -> some View {
        HStack {
            if msg.fromUser { Spacer(minLength: 44) }
            VStack(alignment: .leading, spacing: 6) {
                if msg.fromUser {
                    Text(msg.text)
                        .font(.body)
                } else if msg.isError {
                    Label(msg.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                    if !lastQuestion.isEmpty {
                        Button("重试") {
                            send(lastQuestion, appendUserBubble: false)
                        }
                        .font(.caption.weight(.semibold))
                        .appGlassButton()
                        .controlSize(.small)
                    }
                } else {
                    DiaryMarkdownView(markdown: msg.text)
                }
                if let meta = msg.metaNote, !meta.isEmpty {
                    Text(meta)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .appGlassSurface(
                cornerRadius: 16,
                tint: msg.fromUser ? AppGlassTheme.centerAccent : (msg.isError ? .red : nil),
                borderTint: msg.fromUser ? AppGlassTheme.centerAccent : (msg.isError ? .red : nil)
            )
            if !msg.fromUser { Spacer(minLength: 28) }
        }
    }

    private func send(_ rawText: String, appendUserBubble: Bool = true) {
        let q = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isLoading else { return }
        inputFocused = false
        dismissKeyboard()

        guard modeStore.mode.allowsManualPureAI else {
            saverPromptFeature = "财务 agent 问账"
            return
        }
        let token = Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            messages.append(FinanceChatItem(fromUser: false, text: "还没填服务器令牌，请先去「设置 → 日记与同步」填写令牌。", isError: true))
            return
        }

        lastQuestion = q
        if appendUserBubble {
            messages.append(FinanceChatItem(fromUser: true, text: q))
            input = ""
            DispatchQueue.main.async { input = "" }
        }
        isLoading = true

        let history = messages.dropLast(appendUserBubble ? 1 : 0).suffix(10).compactMap { item -> FinanceAgentHistoryPayload? in
            guard !item.isError else { return nil }
            return FinanceAgentHistoryPayload(role: item.fromUser ? "user" : "assistant", content: item.text)
        }
        guard let snapshot = FinanceAgentClient.buildSnapshotIfReadable(from: ledgerStore) else {
            isLoading = false
            messages.append(FinanceChatItem(
                fromUser: false,
                text: "本机账本文件当前不可读，已停止发送问账快照，避免误报为空账。请先恢复账本后重试。",
                isError: true
            ))
            return
        }
        let srvURL = diaryStore.serverURL
        let allowOSS = diaryStore.consentStore.consent(for: srvURL).financeAskAllowOSS
        if let blockReason = FinanceAskConsentGate.blockingReason(allowOSS: allowOSS, health: diaryStore.lastHealth) {
            isLoading = false
            messages.append(FinanceChatItem(
                fromUser: false,
                text: blockReason,
                isError: true
            ))
            return
        }

        Task {
            do {
                let resp = try await FinanceAgentClient.ask(
                    serverURL: srvURL,
                    token: token,
                    question: q,
                    history: history,
                    snapshot: snapshot,
                    allowOSS: allowOSS
                )
                await MainActor.run {
                    isLoading = false
                    if resp.ok, let ans = resp.answer, !ans.isEmpty {
                        var metaParts: [String] = []
                        if let calls = resp.toolCalls, calls > 0 {
                            metaParts.append("调用 \(calls) 次财务工具")
                        }
                        if let m = resp.model, !m.isEmpty {
                            metaParts.append(m)
                        }
                        if let b = resp.ossBytesRead, b > 0 {
                            metaParts.append("OSS \(DiaryPhotoStore.formattedSize(b))")
                        }
                        messages.append(FinanceChatItem(
                            fromUser: false,
                            text: ans,
                            metaNote: metaParts.isEmpty ? nil : metaParts.joined(separator: " · ")
                        ))
                    } else {
                        messages.append(FinanceChatItem(
                            fromUser: false,
                            text: resp.error ?? "财务问账暂不可用",
                            isError: true
                        ))
                    }
                }
            } catch {
                await MainActor.run {
                    isLoading = false
                    messages.append(FinanceChatItem(
                        fromUser: false,
                        text: error.localizedDescription,
                        isError: true
                    ))
                }
            }
        }
    }
}
