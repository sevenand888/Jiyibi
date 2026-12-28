import SwiftUI
import UIKit

// MARK: - Digest Status Presentation Helper

private func digestStatusShortLabel(_ status: DiaryDigestStatus) -> String {
    switch status {
    case .noTextFragments:
        return "仅照片"
    case .generating:
        return "整理中…"
    case .pending:
        return "待整理"
    case .stale(let manual):
        return manual ? "原稿已改 · 已手改" : "待更新"
    case .upToDate(let manual):
        return manual ? "已手改" : "已整理"
    }
}

private func digestStatusColor(_ status: DiaryDigestStatus) -> Color {
    switch status {
    case .noTextFragments:
        return .secondary
    case .generating:
        return .accentColor
    case .pending:
        return .orange
    case .stale:
        return .orange
    case .upToDate(let manual):
        return manual ? .purple : .green
    }
}

// MARK: - Today Digest Strip (Record Page)

struct DiaryTodayDigestStrip: View {
    @EnvironmentObject var diaryStore: DiaryStore
    let onOrganizeTap: () -> Void
    let onOpenBookTap: () -> Void

    var body: some View {
        let todayKey = diaryStore.todayDayKey
        let fragments = diaryStore.todayEntries
        let digest = diaryStore.digest(for: todayKey)
        let status = diaryStore.digestStatus(for: todayKey)
        let hasText = DiaryDigestHelper.hasOrganizableText(in: fragments)
        let hasDigest = !(digest?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let errorNote = diaryStore.digestErrors[todayKey]
        let isGenerating = diaryStore.generatingDigestDays.contains(todayKey)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(hasText ? Color.accentColor : Color.secondary)

                Text(statusCaption(status: status, digest: digest, errorNote: errorNote, hasText: hasText))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                if hasDigest {
                    Button("看整理稿") {
                        onOpenBookTap()
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.borderless)
                }

                if hasText {
                    Button {
                        onOrganizeTap()
                    } label: {
                        if isGenerating {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 56)
                        } else {
                            Text(hasDigest ? "更新整理" : "整理今天")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                    .controlSize(.mini)
                    .disabled(isGenerating)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .appGlassSurface(cornerRadius: 14)
    }

    private func statusCaption(
        status: DiaryDigestStatus,
        digest: DiaryDailyDigest?,
        errorNote: String?,
        hasText: Bool
    ) -> String {
        if !hasText {
            return "记录文字碎片后可整理成一篇"
        }
        switch status {
        case .generating:
            return "正在整理今天的内容…"
        case .pending:
            if let errorNote, !errorNote.isEmpty {
                return "待整理（\(errorNote)）"
            }
            if AIModeStore.current == .saver {
                return "待整理 · 省钱模式不调用 AI（点整理可去设置切换）"
            }
            if !diaryStore.hasCurrentAIAPIKey {
                return "待整理（未配置 \(diaryStore.currentAIProviderDisplayName) Key）"
            }
            return AIModeStore.current == .ai
                ? "待整理 · AI 模式随时可点整理，自动仍闲时"
                : "待整理 · 闲时自动整理，也可手动点整理"
        case .stale(let manual):
            if let errorNote, !errorNote.isEmpty {
                return manual ? "原稿已改（已保留手改稿）" : "待更新（\(errorNote)）"
            }
            return manual ? "原稿已有变动，已保留手动整理稿" : "原稿已有变动，整理稿已过期"
        case .upToDate(let manual):
            if manual {
                return "今天整理稿已手动编辑"
            }
            if let updated = digest?.updatedAt {
                return "今天已整理 · \(diaryShortTime(updated))"
            }
            return "今天已整理"
        case .noTextFragments:
            return "仅含照片，无需文字整理"
        }
    }
}

// MARK: - Digest Sync Conflict Banner

struct DiaryDigestConflictBanner: View {
    @EnvironmentObject var diaryStore: DiaryStore
    let conflict: DiaryDigestConflictItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("整理稿同步冲突（\(conflict.local.logicalDate)）", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("本机：\(conflict.local.text.prefix(40))…")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("服务器：\(conflict.remote.text.prefix(40))…")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("保留本机") { diaryStore.resolveDigestConflict(conflict, keepLocal: true) }
                    .appGlassProminentButton(tint: .orange)
                    .controlSize(.small)
                Button("采用服务器") { diaryStore.resolveDigestConflict(conflict, keepLocal: false) }
                    .appGlassButton()
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassSurface(cornerRadius: 14, tint: .orange, borderTint: .orange)
    }
}

// MARK: - One-Page-Per-Day View (Upper: 原稿 Fragments | Lower: AI 整理 Digest)

struct DiaryDayPageView: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @EnvironmentObject var ledgerStore: LedgerStore

    let dayKey: String
    let todayKey: String
    let fragments: [DiaryEntry]
    let digest: DiaryDailyDigest?
    let onEditFragment: (DiaryEntry) -> Void
    let onDeleteFragment: (DiaryEntry) -> Void
    let onTapPhoto: ([DiaryPhoto], Int) -> Void
    let onEditDigest: (String) -> Void
    var onAddFragment: ((String) -> Void)? = nil

    @State private var showOverwriteConfirm = false
    @State private var copiedRaw = false
    @State private var copiedDigest = false

    private var isToday: Bool { dayKey == todayKey }

    var body: some View {
        let status = diaryStore.digestStatus(for: dayKey)
        let isGenerating = diaryStore.generatingDigestDays.contains(dayKey)
        let hasTextFragments = DiaryDigestHelper.hasOrganizableText(in: fragments)
        let digestText = digest?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasDigest = !digestText.isEmpty
        let totalPhotos = DiaryDigestHelper.totalPhotoCount(in: fragments)
        let errorNote = diaryStore.digestErrors[dayKey]

        VStack(alignment: .leading, spacing: 14) {
            // Day page header
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(DiaryCalendar.displayTitle(for: dayKey, todayKey: todayKey))
                    .font(.title3.bold())
                Text(dayKey)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(digestStatusShortLabel(status))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(digestStatusColor(status).opacity(0.13), in: Capsule())
                    .foregroundStyle(digestStatusColor(status))
            }

            // MARK: Upper Section — 原稿 (Fragments in chronological order)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Label("原稿", systemImage: "text.alignleft")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("\(fragments.count) 条")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if totalPhotos > 0 {
                        Text("· \(totalPhotos) 张图")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let onAddFragment {
                        Button {
                            onAddFragment(dayKey)
                        } label: {
                            Label("补记", systemImage: "plus")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("补记这一天")
                    }
                    if !fragments.isEmpty {
                        Button {
                            let text = DiaryDigestHelper.formatRawCopyText(dayKey: dayKey, fragments: fragments)
                            UIPasteboard.general.string = text
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            copiedRaw = true
                            diaryStore.showFeedback("已复制原稿", tone: .success)
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copiedRaw = false
                            }
                        } label: {
                            Label(copiedRaw ? "已复制" : "复制原稿", systemImage: copiedRaw ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if fragments.isEmpty {
                    Text("当天暂无原稿碎片")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 6)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(fragments.enumerated()), id: \.element.id) { idx, entry in
                            if idx > 0 {
                                Divider()
                                    .opacity(0.55)
                                    .padding(.vertical, 10)
                            }
                            DiaryFragmentInlineRow(
                                entry: entry,
                                linkedTxs: linkedTxs(for: entry),
                                onEdit: { onEditFragment(entry) },
                                onDelete: { onDeleteFragment(entry) },
                                onTapPhoto: { photoIdx in onTapPhoto(entry.photos, photoIdx) }
                            )
                        }
                    }
                }
            }

            // Clear visual divider between 原稿 (upper) and AI 整理 (lower)
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(height: 1)
                .padding(.vertical, 4)

            // MARK: Lower Section — AI 整理 (Single coherent article)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Label("AI 整理", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    if digest?.editedManually == true {
                        Text("已手改")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                            .foregroundStyle(.purple)
                    }
                    Spacer()

                    if hasDigest {
                        Button {
                            UIPasteboard.general.string = digestText
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            copiedDigest = true
                            diaryStore.showFeedback("已复制整理稿", tone: .success)
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copiedDigest = false
                            }
                        } label: {
                            Image(systemName: copiedDigest ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.medium))
                                .frame(width: 28, height: 28)
                                .background(Color.primary.opacity(0.065), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("复制整理稿")
                    }

                    Button {
                        onEditDigest(dayKey)
                    } label: {
                        Text(hasDigest ? "编辑" : "手写")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.065), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if hasTextFragments {
                        Button {
                            if digest?.editedManually == true {
                                showOverwriteConfirm = true
                            } else {
                                Task { await diaryStore.organizeDay(dayKey, manual: true, overwriteManual: true) }
                            }
                        } label: {
                            if isGenerating {
                                ProgressView()
                                    .controlSize(.mini)
                                    .frame(width: 48)
                            } else {
                                Text(hasDigest ? "重新整理" : (isToday ? "整理今天" : "整理这一天"))
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                        .controlSize(.mini)
                        .disabled(isGenerating)
                    }
                }

                if hasDigest {
                    if totalPhotos > 0 {
                        Text("共附 \(totalPhotos) 张照片（见上方原稿）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(digestText)
                        .font(.body)
                        .lineSpacing(5)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(12)
                        .appGlassSurface(
                            cornerRadius: 12,
                            tint: AppGlassTheme.centerAccent,
                            borderTint: AppGlassTheme.centerAccent,
                            borderWidth: 0.75
                        )
                } else {
                    Text(emptyDigestHint(status: status, errorNote: errorNote, hasTextFragments: hasTextFragments))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .appGlassSurface(cornerRadius: 12)
                }

                // Quiet small-text footer hint (never popup spam)
                if let foot = digestFooterHint(status: status, digest: digest, errorNote: errorNote, hasDigest: hasDigest) {
                    Text(foot)
                        .font(.caption2)
                        .foregroundStyle(isWarningFoot(status: status, errorNote: errorNote) ? Color.orange : Color.secondary)
                }
            }

            // MARK: Work Section — 上班干了啥 (iRecorder work-session cards,
            // separate from 原稿/整理稿; hidden entirely on days without cards)
            let workCards = diaryStore.workCards(for: dayKey)
            if !workCards.isEmpty {
                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(height: 1)
                    .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Label("上班干了啥", systemImage: "briefcase")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("\(workCards.count) 个时段")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(workCards.enumerated()), id: \.element.id) { idx, card in
                            if idx > 0 {
                                Divider()
                                    .opacity(0.55)
                                    .padding(.vertical, 8)
                            }
                            WorkSessionCardRow(card: card)
                        }
                    }
                    .padding(12)
                    .appGlassSurface(cornerRadius: 12)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassCard(cornerRadius: 20, padding: 16)
        .confirmationDialog(
            "覆盖手动编辑的整理稿？",
            isPresented: $showOverwriteConfirm,
            titleVisibility: .visible
        ) {
            Button("确认覆盖并重新生成", role: .destructive) {
                Task { await diaryStore.organizeDay(dayKey, manual: true, overwriteManual: true) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这一天的整理稿被你手动修改过，重新生成将用 AI 新结果替换整理稿内容（上方原稿碎片不会被修改）。")
        }
    }

    private func linkedTxs(for entry: DiaryEntry) -> [Tx] {
        guard !entry.linkedTxIds.isEmpty else { return [] }
        let set = Set(entry.linkedTxIds)
        return ledgerStore.txs.filter { set.contains($0.id) }
    }

    private func emptyDigestHint(status: DiaryDigestStatus, errorNote: String?, hasTextFragments: Bool) -> String {
        if !hasTextFragments {
            return "当天仅有照片，没有可整理的文字碎片。"
        }
        if case .generating = status {
            return "正在把原稿碎片按时间顺序整理成一篇…"
        }
        if let errorNote, !errorNote.isEmpty {
            return "待整理（\(errorNote)）"
        }
        if AIModeStore.current == .saver {
            return "待整理 · 省钱模式下不调用 AI，点右上角可跳转到设置切换模式。"
        }
        if !diaryStore.hasCurrentAIAPIKey {
            return "待整理（未配置 \(diaryStore.currentAIProviderDisplayName) API Key，请去「设置 → AI 解析」配置）"
        }
        if isToday {
            return "待整理 · 闲时或凌晨 \(diaryStore.dayRolloverHour):00 归档后自动整理，也可点右上角「整理今天」。"
        }
        return "待整理 · 可点右上角「整理这一天」立即生成。"
    }

    private func digestFooterHint(
        status: DiaryDigestStatus,
        digest: DiaryDailyDigest?,
        errorNote: String?,
        hasDigest: Bool
    ) -> String? {
        guard hasDigest else { return nil }
        var parts: [String] = []
        switch status {
        case .stale(let manual):
            if manual {
                parts.append("原稿已有新增或修改；已保留你的手动整理稿，如需更新请手动重新整理")
            } else {
                parts.append("原稿已有新增或修改，整理稿待更新")
            }
        case .upToDate(let manual):
            if manual {
                parts.append("已手动编辑，自动整理不会覆盖")
            } else if let genAt = digest?.generatedAt {
                parts.append("整理于 \(diaryDateTimeText(genAt)) · 仅顺句纠错，不覆盖原稿")
            }
        case .generating:
            parts.append("正在重新整理…")
        case .pending, .noTextFragments:
            break
        }
        if let errorNote, !errorNote.isEmpty {
            parts.append(errorNote)
        }
        if let d = digest, d.syncState == .dirty || d.syncState == .localOnly {
            parts.append("待同步")
        } else if digest?.syncState == .conflict {
            parts.append("同步冲突")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func isWarningFoot(status: DiaryDigestStatus, errorNote: String?) -> Bool {
        if let errorNote, !errorNote.isEmpty { return true }
        if case .stale = status { return true }
        return false
    }
}

// MARK: - Inline Fragment Row Inside Day Page (Upper "原稿" Section)

struct DiaryFragmentInlineRow: View {
    let entry: DiaryEntry
    let linkedTxs: [Tx]
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onTapPhoto: (Int) -> Void

    @State private var showRaw = false

    private var trimmedText: String {
        entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                let iconName: String = {
                    if trimmedText.isEmpty && !entry.photos.isEmpty { return "photo" }
                    return entry.source == .voice ? "waveform" : "text.alignleft"
                }()
                Image(systemName: iconName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(diaryShortTime(entry.createdAt))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                if !entry.photos.isEmpty {
                    HStack(spacing: 2) {
                        Image(systemName: "photo")
                        Text("\(entry.photos.count)")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                if entry.syncState == .dirty || entry.syncState == .localOnly {
                    Image(systemName: "icloud.slash")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("待同步")
                } else if entry.syncState == .conflict {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("同步冲突")
                }
                Spacer()
                Menu {
                    Button { onEdit() } label: { Label("编辑碎片", systemImage: "pencil") }
                    Button(role: .destructive) { onDelete() } label: { Label("删除碎片", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 22)
                }
                .accessibilityLabel("碎片操作")
            }

            if !trimmedText.isEmpty {
                Text(entry.text)
                    .font(.subheadline)
                    .lineSpacing(3.5)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !entry.photos.isEmpty {
                DiaryPhotoGridView(
                    photos: entry.photos,
                    showUploadBadge: true,
                    onTapPhoto: onTapPhoto
                )
                .padding(.top, 2)
            }

            let trimmedRaw = entry.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRaw.isEmpty && trimmedRaw != trimmedText {
                DisclosureGroup("原始识别", isExpanded: $showRaw) {
                    Text(trimmedRaw)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            if !entry.mood.isEmpty || !entry.topics.isEmpty || !entry.people.isEmpty {
                DiaryTagRow(mood: entry.mood, topics: entry.topics, people: entry.people)
            }

            if !linkedTxs.isEmpty {
                HStack(spacing: 6) {
                    ForEach(linkedTxs) { tx in
                        HStack(spacing: 4) {
                            Image(systemName: categoryIcon(tx.category)).font(.caption2)
                            Text("\(tx.category) \(yuan(tx.amount))").font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.065), in: Capsule())
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button { onEdit() } label: { Label("编辑碎片", systemImage: "pencil") }
            Button(role: .destructive) { onDelete() } label: { Label("删除碎片", systemImage: "trash") }
        }
    }
}

// MARK: - Edit Daily Digest Sheet

struct DiaryDigestEditRequest: Identifiable {
    let id: String // dayKey
    let dayKey: String
    let initialText: String
    let fragmentsCount: Int
}

struct DiaryDigestEditSheet: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @Environment(\.dismiss) var dismiss

    let request: DiaryDigestEditRequest
    @State private var text: String
    @FocusState private var editorFocused: Bool

    init(request: DiaryDigestEditRequest) {
        self.request = request
        _text = State(initialValue: request.initialText)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Section {
                    TextEditor(text: $text)
                        .font(.body)
                        .frame(minHeight: 220)
                        .focused($editorFocused)
                        .id("digest-editor")
                } header: {
                    Text("AI 整理稿 · \(request.dayKey)")
                } footer: {
                    Text("保存后会标记为「已手动编辑」，自动整理不会覆盖它；原稿碎片（\(request.fragmentsCount) 条）绝不会被修改。")
                }
            }
            .appGlassListCanvas()
            .background(KeyboardDismissOnTap())
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: editorFocused) { _, focused in
                if focused {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("digest-editor", anchor: .center)
                        }
                    }
                }
            }
            }
            .navigationTitle("编辑整理稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        editorFocused = false
                        dismissKeyboard()
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        dismissKeyboard()
                        diaryStore.saveManualDigest(logicalDate: request.dayKey, newText: text)
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - Work Session Card Row (上班干了啥)

struct WorkSessionCardRow: View {
    let card: WorkSessionCardPayload

    private var timeRange: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = DiaryCalendar.shanghaiTimeZone
        fmt.dateFormat = "HH:mm"
        let start = fmt.string(from: Date(timeIntervalSince1970: TimeInterval(card.startAt) / 1000))
        let end = fmt.string(from: Date(timeIntervalSince1970: TimeInterval(card.endAt) / 1000))
        return "\(start)–\(end)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(timeRange)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                if !card.mainApps.isEmpty {
                    Text(card.mainApps.joined(separator: "、"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer()
            }
            Text(card.hasSummary ? card.summary : "归纳待生成")
                .font(.body)
                .lineSpacing(4)
                .foregroundStyle(card.hasSummary ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }
}
