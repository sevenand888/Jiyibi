import SwiftUI
import UIKit
import PhotosUI
import AVFoundation

// MARK: - Confirmation Card (Single Gate Before Saving)

struct DiaryConfirmationCard: View {
    let draft: DiaryDraft
    @FocusState.Binding var isBodyFocused: Bool
    let onTextChange: (String) -> Void
    let onUnlockText: () -> Void
    let onToggleBill: (UUID) -> Void
    let onEditBill: (DiaryBillCandidate) -> Void
    let onRemoveBill: (UUID) -> Void
    let onAddPhoto: () -> Void
    let onPastePhotoBatch: ((ImagePasteBatch) -> Void)?
    let onRemovePhoto: (DiaryPhoto) -> Void
    let onTapPhoto: (Int) -> Void
    let onConfirm: () -> Void
    let onDiscard: () -> Void

    @StateObject private var clipboardMonitor = ClipboardImageMonitor()
    @State private var bodyText: String
    @State private var showRawText = false

    init(
        draft: DiaryDraft,
        isBodyFocused: FocusState<Bool>.Binding,
        onTextChange: @escaping (String) -> Void,
        onUnlockText: @escaping () -> Void,
        onToggleBill: @escaping (UUID) -> Void,
        onEditBill: @escaping (DiaryBillCandidate) -> Void,
        onRemoveBill: @escaping (UUID) -> Void,
        onAddPhoto: @escaping () -> Void,
        onPastePhotoBatch: ((ImagePasteBatch) -> Void)? = nil,
        onRemovePhoto: @escaping (DiaryPhoto) -> Void,
        onTapPhoto: @escaping (Int) -> Void,
        onConfirm: @escaping () -> Void,
        onDiscard: @escaping () -> Void
    ) {
        self.draft = draft
        self._isBodyFocused = isBodyFocused
        self.onTextChange = onTextChange
        self.onUnlockText = onUnlockText
        self.onToggleBill = onToggleBill
        self.onEditBill = onEditBill
        self.onRemoveBill = onRemoveBill
        self.onAddPhoto = onAddPhoto
        self.onPastePhotoBatch = onPastePhotoBatch
        self.onRemovePhoto = onRemovePhoto
        self.onTapPhoto = onTapPhoto
        self.onConfirm = onConfirm
        self.onDiscard = onDiscard
        _bodyText = State(initialValue: draft.diaryText)
    }

    private func flushBodyEdit() {
        if bodyText != draft.diaryText {
            onTextChange(bodyText)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top status row
            HStack(spacing: 6) {
                Image(systemName: draft.source == .voice ? "waveform" : "text.quote")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(draft.revisionCount > 0 ? "待确认草稿 · 已修改 \(draft.revisionCount) 次" : "待确认草稿 · 未保存")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                Text(draft.dayKey)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            // Understanding summary ("我理解的是…")
            Text(draft.summary)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if let warn = draft.warningMessage, !warn.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(warn)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }

            // Editable diary body
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(draft.photos.isEmpty ? "日记正文（可直接修改）" : "日记正文（可留空只存照片）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isBodyFocused {
                        Button("完成") {
                            flushBodyEdit()
                            isBodyFocused = false
                            dismissDiaryKeyboard()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                        .accessibilityLabel("完成编辑日记正文")
                    } else if draft.diaryTextManuallyEdited {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.fill").font(.caption2)
                            Text("已手动编辑")
                            Button("允许AI改写", action: onUnlockText)
                                .font(.caption2.weight(.semibold))
                                .buttonStyle(.borderless)
                        }
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    }
                }
                .frame(minHeight: 22)

                // Keep TextEditor bound purely to local @State so typing and Chinese Pinyin
                // markedTextRange composition never trigger @Published activeDraft redraws.
                // Changes are flushed on blur, Done, Confirm, and draft-mutating actions.
                TextEditor(text: $bodyText)
                    .font(.body)
                    .focused($isBodyFocused)
                    .frame(minHeight: draft.photos.isEmpty ? 96 : 72, maxHeight: 220)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .appGlassSurface(
                        cornerRadius: 12,
                        borderTint: (draft.diaryTextManuallyEdited && !isBodyFocused) ? .orange : nil,
                        borderWidth: (draft.diaryTextManuallyEdited && !isBodyFocused) ? 1.0 : 0.65
                    )
                    .id("confirmation-body-editor")
                    .accessibilityLabel("确认卡日记正文编辑框")
                    .onChange(of: isBodyFocused) { _, focused in
                        if !focused {
                            flushBodyEdit()
                        }
                    }
                    .onChange(of: draft.id) { _, _ in
                        if bodyText != draft.diaryText {
                            bodyText = draft.diaryText
                        }
                    }
                    .onChange(of: draft.revisionCount) { _, _ in
                        if !isBodyFocused && bodyText != draft.diaryText {
                            bodyText = draft.diaryText
                        }
                    }
                    .onChange(of: draft.diaryText) { _, newValue in
                        if !isBodyFocused && bodyText != newValue {
                            bodyText = newValue
                        }
                    }
                    .onDisappear {
                        flushBodyEdit()
                    }
            }

            // Attached photos (preserved across voice/text revisions)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(draft.photos.isEmpty ? "照片（可选）" : "照片（\(draft.photos.count) 张 · 改稿不会丢失）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if clipboardMonitor.hasImage, let onPastePhotoBatch {
                        PasteButton(supportedContentTypes: [.image]) { providers in
                            flushBodyEdit()
                            Task {
                                let batch = await ImagePasteSupport.loadImageData(
                                    from: providers,
                                    maxCount: ImagePasteLimits.diaryBatchMaxImages,
                                    limitLabel: "日记"
                                )
                                await MainActor.run {
                                    onPastePhotoBatch(batch)
                                }
                            }
                        }
                        .buttonBorderShape(.capsule)
                        .controlSize(.mini)
                        .tint(AppGlassTheme.centerAccent)
                        .accessibilityLabel("粘贴照片到草稿")
                    }
                    Button {
                        flushBodyEdit()
                        onAddPhoto()
                    } label: {
                        Label("添加照片", systemImage: "photo.badge.plus")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                }

                if !draft.photos.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(draft.photos.enumerated()), id: \.element.id) { idx, photo in
                                DiaryPhotoThumbnailView(
                                    photo: photo,
                                    size: 74,
                                    showUploadBadge: false,
                                    onTap: {
                                        flushBodyEdit()
                                        onTapPhoto(idx)
                                    },
                                    onRemove: {
                                        flushBodyEdit()
                                        onRemovePhoto(photo)
                                    }
                                )
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // Uncertain fragments (if any)
            if !draft.uncertain.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("不太确定：\(draft.uncertain.joined(separator: "、"))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // Lightweight tags (only if non-empty)
            if !draft.mood.isEmpty || !draft.topics.isEmpty || !draft.people.isEmpty {
                DiaryTagRow(mood: draft.mood, topics: draft.topics, people: draft.people)
            }

            // Collapsible original transcript
            if !draft.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DisclosureGroup(isExpanded: $showRawText) {
                    Text(draft.rawText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                } label: {
                    Text("原始识别文字")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

            // CRITICAL REQUIREMENT:
            // Bill candidates are NOT a fixed block! Omit completely when empty.
            if !draft.billCandidates.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                    Text("顺便记一笔？")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(draft.billCandidates) { bill in
                        HStack(spacing: 10) {
                            Button {
                                flushBodyEdit()
                                onToggleBill(bill.id)
                            } label: {
                                Image(systemName: bill.isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(bill.isSelected ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(bill.isSelected ? "取消勾选这笔账" : "勾选顺便记这笔账")

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("\(bill.category) \(yuan(bill.amountYuan))")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(bill.isSelected ? Color.primary : Color.secondary)
                                    if bill.type == .income {
                                        Text("收入")
                                            .font(.caption2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.green.opacity(0.15), in: Capsule())
                                            .foregroundStyle(.green)
                                    }
                                    if bill.manuallyEdited {
                                        Image(systemName: "lock.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                let detail = [bill.merchant, bill.note].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty {
                                    Text(detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()

                            Button {
                                flushBodyEdit()
                                onEditBill(bill)
                            } label: {
                                Text("改")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.primary.opacity(0.07), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("编辑记账候选")

                            Button {
                                flushBodyEdit()
                                onRemoveBill(bill.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除这条记账候选")
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(bill.isSelected ? AppGlassTheme.selectionBackground : Color.primary.opacity(0.045))
                        )
                    }
                }
            }

            // Action buttons
            HStack(spacing: 12) {
                Button(role: .destructive, action: onDiscard) {
                    Text("丢弃")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .appGlassButton()

                Button {
                    flushBodyEdit()
                    isBodyFocused = false
                    onConfirm()
                } label: {
                    Text(confirmButtonTitle)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
            }
            .padding(.top, 2)

            Text("确认前不会保存到日记库、账本或服务器。也可继续发语音或打字修改这份草稿，已选照片会保留。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .modifier(DiaryCardSurface())
    }

    private var confirmButtonTitle: String {
        let selectedCount = draft.billCandidates.filter { $0.isSelected }.count
        if selectedCount > 0 {
            return "确认保存并记 \(selectedCount) 笔"
        }
        if draft.diaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !draft.photos.isEmpty {
            return "确认保存照片"
        }
        return "确认保存"
    }
}

// MARK: - Conflict Banner

struct DiaryConflictBanner: View {
    @EnvironmentObject var diaryStore: DiaryStore
    let conflict: DiaryConflictItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("发现同步冲突（\(conflict.local.dayKey)）", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("本机：\(conflict.local.text.prefix(40))…")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("服务器：\(conflict.remote.text.prefix(40))…")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("保留本机") { diaryStore.resolveConflict(conflict, keepLocal: true) }
                    .appGlassProminentButton(tint: .orange)
                    .controlSize(.small)
                Button("采用服务器") { diaryStore.resolveConflict(conflict, keepLocal: false) }
                    .appGlassButton()
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassSurface(cornerRadius: 14, tint: .orange, borderTint: .orange)
    }
}

// MARK: - Tag Chips & Entry Card

struct DiaryTagRow: View {
    let mood: [String]
    let topics: [String]
    let people: [String]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(mood, id: \.self) { m in
                    chip(m, icon: "face.smiling", tint: .purple)
                }
                ForEach(topics, id: \.self) { t in
                    chip(t, icon: "number", tint: .blue)
                }
                ForEach(people, id: \.self) { p in
                    chip(p, icon: "person", tint: .teal)
                }
            }
        }
    }

    private func chip(_ text: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.caption2)
            Text(text).font(.caption2)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.12), in: Capsule())
        .foregroundStyle(tint)
    }
}

struct DiaryCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.appGlassCard(
            cornerRadius: 22,
            padding: 16,
            borderTint: AppGlassTheme.centerAccent,
            borderWidth: 1.0
        )
    }
}

struct DiaryEntryCard: View {
    let entry: DiaryEntry
    let linkedTxs: [Tx]
    let onEdit: () -> Void
    let onDelete: () -> Void
    var onTapPhoto: ((Int) -> Void)? = nil
    @State private var showRaw = false

    private var trimmedText: String {
        entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                let iconName: String = {
                    if trimmedText.isEmpty && !entry.photos.isEmpty { return "photo" }
                    return entry.source == .voice ? "waveform" : "text.alignleft"
                }()
                Image(systemName: iconName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(diaryShortTime(entry.createdAt))
                    .font(.caption.monospacedDigit())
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
                    Button { onEdit() } label: { Label("编辑", systemImage: "pencil") }
                    Button(role: .destructive) { onDelete() } label: { Label("删除", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 24)
                }
                .accessibilityLabel("条目操作")
            }

            if !trimmedText.isEmpty {
                Text(entry.text)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !entry.photos.isEmpty {
                DiaryPhotoGridView(
                    photos: entry.photos,
                    showUploadBadge: true,
                    onTapPhoto: { idx in onTapPhoto?(idx) }
                )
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

            // Read-only linked bill summary chips (ONLY amount & category; no diary text in bills)
            if !linkedTxs.isEmpty {
                HStack(spacing: 6) {
                    ForEach(linkedTxs) { tx in
                        HStack(spacing: 4) {
                            Image(systemName: categoryIcon(tx.category)).font(.caption2)
                            Text("\(tx.category) \(yuan(tx.amount))").font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.065), in: Capsule())
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassCard(cornerRadius: 18, padding: 14)
        .contextMenu {
            Button { onEdit() } label: { Label("编辑", systemImage: "pencil") }
            Button(role: .destructive) { onDelete() } label: { Label("删除", systemImage: "trash") }
        }
    }
}

// MARK: - Edit Bill Candidate Sheet

struct DiaryBillCandidateEditSheet: View {
    @EnvironmentObject var ledgerStore: LedgerStore
    @Environment(\.dismiss) var dismiss

    let candidate: DiaryBillCandidate
    let onSave: (TxType, Int, String, String, String) -> Void

    @State private var type: TxType
    @State private var amountText: String
    @State private var category: String
    @State private var merchant: String
    @State private var note: String
    private enum CandidateField: Hashable { case amount, merchant, note }
    @FocusState private var focusedField: CandidateField?

    init(
        candidate: DiaryBillCandidate,
        onSave: @escaping (TxType, Int, String, String, String) -> Void
    ) {
        self.candidate = candidate
        self.onSave = onSave
        _type = State(initialValue: candidate.type)
        _amountText = State(initialValue: String(format: "%.2f", candidate.amountYuan))
        _category = State(initialValue: candidate.category)
        _merchant = State(initialValue: candidate.merchant)
        _note = State(initialValue: candidate.note)
    }

    var body: some View {
        let parsedAmount = Double(amountText.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces))
        let validAmount = (parsedAmount ?? 0) > 0 && (parsedAmount?.isFinite == true)
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Picker("类型", selection: $type) {
                    ForEach(TxType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text("¥").font(.title2)
                    TextField("金额", text: $amountText)
                        .keyboardType(.decimalPad)
                        .font(.title2.bold())
                        .focused($focusedField, equals: .amount)
                }
                .id(CandidateField.amount)

                CompactCategoryPickerRow(selection: $category, type: type)

                TextField("商品（流水大字）", text: $note)
                    .focused($focusedField, equals: .note)
                    .id(CandidateField.note)
                TextField("商户/平台（小字，可选）", text: $merchant)
                    .focused($focusedField, equals: .merchant)
                    .id(CandidateField.merchant)
            }
            .appGlassListCanvas()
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
            .navigationTitle("修改记账候选")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { dismissDiaryKeyboard() }
                }
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let amount = parsedAmount, amount > 0 else { return }
                        dismissDiaryKeyboard()
                        onSave(type, Int((amount * 100).rounded()), category, merchant, note)
                        dismiss()
                    }
                    .disabled(!validAmount)
                }
            }
            .onChange(of: type) { _, newType in
                let list = ledgerStore.categories(for: newType)
                if !list.contains(category), let first = list.first {
                    category = first
                }
            }
        }
    }
}

// MARK: - Edit Confirmed Entry Sheet

struct DiaryEntryEditSheet: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @Environment(\.dismiss) var dismiss

    let entry: DiaryEntry
    @State private var text: String
    @State private var moodText: String
    @State private var topicsText: String
    @State private var peopleText: String
    @State private var photos: [DiaryPhoto]
    @State private var removedFileNames: [String] = []
    @State private var addedTempFileNames: [String] = []
    @StateObject private var clipboardMonitor = ClipboardImageMonitor()
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isAddingPhotos = false
    @State private var photoPasteNotice: String?
    @State private var viewerRequest: DiaryPhotoViewerRequest?
    @State private var showRaw = false
    @State private var selectedDate: Date
    private enum EditField: Hashable { case body, mood, topics, people }
    @FocusState private var focusedField: EditField?

    init(entry: DiaryEntry) {
        self.entry = entry
        _text = State(initialValue: entry.text)
        _moodText = State(initialValue: entry.mood.joined(separator: "、"))
        _topicsText = State(initialValue: entry.topics.joined(separator: "、"))
        _peopleText = State(initialValue: entry.people.joined(separator: "、"))
        _photos = State(initialValue: entry.photos)
        _selectedDate = State(initialValue: DiaryCalendar.date(fromDayKey: entry.dayKey) ?? entry.createdAt)
    }

    private var selectedDayKey: String {
        DiaryCalendar.calendarDayKey(for: selectedDate)
    }

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !photos.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Section(photos.isEmpty ? "日记正文" : "日记正文（有照片时可留空）") {
                    TextEditor(text: $text)
                        .frame(minHeight: 120)
                        .focused($focusedField, equals: .body)
                        .id(EditField.body)
                }
                Section {
                    if !photos.isEmpty {
                        DiaryPhotoGridView(
                            photos: photos,
                            showUploadBadge: true,
                            onTapPhoto: { idx in
                                viewerRequest = DiaryPhotoViewerRequest(photos: photos, initialIndex: idx)
                            },
                            onRemovePhoto: { photo in
                                photos.removeAll { $0.id == photo.id }
                                if !photo.localFileName.isEmpty {
                                    if addedTempFileNames.contains(photo.localFileName) {
                                        addedTempFileNames.removeAll { $0 == photo.localFileName }
                                        DiaryPhotoStore.deleteLocalFile(fileName: photo.localFileName)
                                    } else {
                                        removedFileNames.append(photo.localFileName)
                                    }
                                }
                            }
                        )
                        .padding(.vertical, 4)
                    }
                    Button {
                        dismissDiaryKeyboard()
                        showPhotoPicker = true
                    } label: {
                        HStack {
                            Label("从相册添加照片", systemImage: "photo.badge.plus")
                            if isAddingPhotos {
                                Spacer()
                                ProgressView().scaleEffect(0.8)
                            }
                        }
                    }
                    .disabled(isAddingPhotos)
                    if clipboardMonitor.hasImage {
                        HStack(spacing: 8) {
                            Label("剪贴板有图片", systemImage: "photo.on.rectangle")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                            PasteButton(supportedContentTypes: [.image]) { providers in
                                dismissDiaryKeyboard()
                                Task {
                                    let batch = await ImagePasteSupport.loadImageData(
                                        from: providers,
                                        maxCount: ImagePasteLimits.diaryBatchMaxImages,
                                        limitLabel: "日记"
                                    )
                                    await MainActor.run {
                                        if batch.hasUsableImages {
                                            appendPhotoData(batch.images, pasteNotice: batch.notice)
                                        } else {
                                            photoPasteNotice = batch.notice ?? "未能读取剪贴板中的图片，请重试"
                                        }
                                    }
                                }
                            }
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .tint(AppGlassTheme.centerAccent)
                            .disabled(isAddingPhotos)
                            .accessibilityLabel("粘贴剪贴板图片")
                        }
                    }
                } header: {
                    Text("照片（\(photos.count) 张）")
                } footer: {
                    if let photoPasteNotice, !photoPasteNotice.isEmpty {
                        Text(photoPasteNotice)
                            .foregroundStyle(.orange)
                    } else if !removedFileNames.isEmpty {
                        Text("保存后会删除已移除的本地照片；已上传至 OSS 的备份暂不自动删除。")
                    }
                }
                Section("标签（用顿号或逗号分隔）") {
                    TextField("情绪", text: $moodText)
                        .focused($focusedField, equals: .mood)
                        .id(EditField.mood)
                    TextField("主题", text: $topicsText)
                        .focused($focusedField, equals: .topics)
                        .id(EditField.topics)
                    TextField("人物", text: $peopleText)
                        .focused($focusedField, equals: .people)
                        .id(EditField.people)
                }
                if !entry.rawText.isEmpty {
                    Section {
                        DisclosureGroup("查看原始识别", isExpanded: $showRaw) {
                            Text(entry.rawText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    DatePicker(
                        "日期",
                        selection: $selectedDate,
                        in: ...Date(),
                        displayedComponents: .date
                    )
                    .environment(\.locale, Locale(identifier: "zh_CN"))
                    .environment(\.timeZone, DiaryCalendar.shanghaiTimeZone)
                    LabeledContent("记录时间", value: diaryDateTimeText(entry.createdAt))
                    LabeledContent("版本", value: "r\(entry.revision)")
                } footer: {
                    if selectedDayKey != entry.dayKey {
                        Text("保存后将从 \(entry.dayKey) 移动到 \(selectedDayKey)")
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            .appGlassListCanvas()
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
            .navigationTitle("编辑日记")
            .photosPicker(
                isPresented: $showPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: 9,
                matching: .images
            )
            .onChange(of: selectedPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                isAddingPhotos = true
                Task {
                    var loadedData: [Data] = []
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            loadedData.append(data)
                        }
                    }
                    let finalLoaded = loadedData
                    await MainActor.run {
                        selectedPhotoItems = []
                        if finalLoaded.isEmpty {
                            isAddingPhotos = false
                            photoPasteNotice = "没能读取选中的照片"
                        } else {
                            appendPhotoData(finalLoaded, pasteNotice: nil)
                        }
                    }
                }
            }
            .fullScreenCover(item: $viewerRequest) { req in
                DiaryPhotoViewerSheet(request: req)
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        focusedField = nil
                        dismissDiaryKeyboard()
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        for tempName in addedTempFileNames {
                            DiaryPhotoStore.deleteLocalFile(fileName: tempName)
                        }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        dismissDiaryKeyboard()
                        diaryStore.updateEntry(
                            entry,
                            newText: text,
                            mood: splitTags(moodText),
                            topics: splitTags(topicsText),
                            people: splitTags(peopleText),
                            photos: photos,
                            removedLocalFileNames: removedFileNames,
                            newDayKey: selectedDayKey
                        )
                        dismiss()
                    }
                    .disabled(!canSave || isAddingPhotos)
                }
            }
        }
    }

    private func appendPhotoData(_ dataItems: [Data], pasteNotice: String?) {
        guard !dataItems.isEmpty else {
            isAddingPhotos = false
            photoPasteNotice = pasteNotice
            return
        }
        isAddingPhotos = true
        photoPasteNotice = pasteNotice
        let initialState: DiaryPhotoUploadState = diaryStore.ossConfig.isConfigured ? .pending : .localOnly
        Task {
            var added: [DiaryPhoto] = []
            var failCount = 0
            for data in dataItems {
                if let photo = try? await DiaryPhotoStore.saveCompressed(data: data, initialState: initialState) {
                    added.append(photo)
                } else {
                    failCount += 1
                }
            }
            let finalAdded = added
            let finalFailCount = failCount
            await MainActor.run {
                isAddingPhotos = false
                if !finalAdded.isEmpty {
                    photos.append(contentsOf: finalAdded)
                    addedTempFileNames.append(contentsOf: finalAdded.map(\.localFileName))
                }
                if let pasteNotice, !pasteNotice.isEmpty {
                    photoPasteNotice = finalFailCount > 0 ? "\(pasteNotice)（另 \(finalFailCount) 张读取或压缩失败）" : pasteNotice
                } else if finalFailCount > 0 {
                    photoPasteNotice = "有 \(finalFailCount) 张照片读取或压缩失败"
                } else {
                    photoPasteNotice = nil
                }
            }
        }
    }

    private func splitTags(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet(charactersIn: "、,， "))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - Backdated Diary Creation Sheet

struct DiaryBackdateRequest: Identifiable, Equatable {
    let dayKey: String
    var id: String { dayKey }
}

struct DiaryBackdateCreateSheet: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @Environment(\.dismiss) var dismiss

    @State private var selectedDate: Date
    @State private var text = ""
    @State private var moodText = ""
    @State private var topicsText = ""
    @State private var peopleText = ""
    @State private var photos: [DiaryPhoto] = []
    @State private var addedTempFileNames: [String] = []
    @StateObject private var clipboardMonitor = ClipboardImageMonitor()
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isAddingPhotos = false
    @State private var photoPasteNotice: String?
    @State private var viewerRequest: DiaryPhotoViewerRequest?

    private enum Field: Hashable { case body, mood, topics, people }
    @FocusState private var focusedField: Field?

    init(initialDayKey: String) {
        _selectedDate = State(initialValue: DiaryCalendar.date(fromDayKey: initialDayKey) ?? Date())
    }

    private var targetDayKey: String {
        DiaryCalendar.calendarDayKey(for: selectedDate)
    }

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !photos.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    Section {
                        DatePicker(
                            "日期",
                            selection: $selectedDate,
                            in: ...Date(),
                            displayedComponents: .date
                        )
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                        .environment(\.timeZone, DiaryCalendar.shanghaiTimeZone)
                    } footer: {
                        Text("将归档到 \(targetDayKey)，保存后可继续在日记本中编辑或生成当天整理稿。")
                    }
                    Section(photos.isEmpty ? "日记正文" : "日记正文（有照片时可留空）") {
                        TextEditor(text: $text)
                            .frame(minHeight: 140)
                            .focused($focusedField, equals: .body)
                            .id(Field.body)
                    }
                    Section {
                        if !photos.isEmpty {
                            DiaryPhotoGridView(
                                photos: photos,
                                showUploadBadge: true,
                                onTapPhoto: { idx in
                                    viewerRequest = DiaryPhotoViewerRequest(photos: photos, initialIndex: idx)
                                },
                                onRemovePhoto: { photo in
                                    photos.removeAll { $0.id == photo.id }
                                    if !photo.localFileName.isEmpty {
                                        addedTempFileNames.removeAll { $0 == photo.localFileName }
                                        DiaryPhotoStore.deleteLocalFile(fileName: photo.localFileName)
                                    }
                                }
                            )
                            .padding(.vertical, 4)
                        }
                        Button {
                            dismissDiaryKeyboard()
                            showPhotoPicker = true
                        } label: {
                            HStack {
                                Label("从相册添加照片", systemImage: "photo.badge.plus")
                                if isAddingPhotos {
                                    Spacer()
                                    ProgressView().scaleEffect(0.8)
                                }
                            }
                        }
                        .disabled(isAddingPhotos)
                        if clipboardMonitor.hasImage {
                            HStack(spacing: 8) {
                                Label("剪贴板有图片", systemImage: "photo.on.rectangle")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                PasteButton(supportedContentTypes: [.image]) { providers in
                                    dismissDiaryKeyboard()
                                    Task {
                                        let batch = await ImagePasteSupport.loadImageData(
                                            from: providers,
                                            maxCount: ImagePasteLimits.diaryBatchMaxImages,
                                            limitLabel: "日记"
                                        )
                                        await MainActor.run {
                                            if batch.hasUsableImages {
                                                appendPhotoData(batch.images, pasteNotice: batch.notice)
                                            } else {
                                                photoPasteNotice = batch.notice ?? "未能读取剪贴板中的图片，请重试"
                                            }
                                        }
                                    }
                                }
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                                .tint(AppGlassTheme.centerAccent)
                                .disabled(isAddingPhotos)
                                .accessibilityLabel("粘贴剪贴板图片")
                            }
                        }
                    } header: {
                        Text("照片（\(photos.count) 张）")
                    } footer: {
                        if let photoPasteNotice, !photoPasteNotice.isEmpty {
                            Text(photoPasteNotice)
                                .foregroundStyle(.orange)
                        }
                    }
                    Section("标签（用顿号或逗号分隔）") {
                        TextField("情绪", text: $moodText)
                            .focused($focusedField, equals: .mood)
                            .id(Field.mood)
                        TextField("主题", text: $topicsText)
                            .focused($focusedField, equals: .topics)
                            .id(Field.topics)
                        TextField("人物", text: $peopleText)
                            .focused($focusedField, equals: .people)
                            .id(Field.people)
                    }
                }
                .appGlassListCanvas()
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
            .navigationTitle("补记日记")
            .photosPicker(
                isPresented: $showPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: 9,
                matching: .images
            )
            .onChange(of: selectedPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                isAddingPhotos = true
                Task {
                    var loadedData: [Data] = []
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            loadedData.append(data)
                        }
                    }
                    let finalLoaded = loadedData
                    await MainActor.run {
                        selectedPhotoItems = []
                        if finalLoaded.isEmpty {
                            isAddingPhotos = false
                            photoPasteNotice = "没能读取选中的照片"
                        } else {
                            appendPhotoData(finalLoaded, pasteNotice: nil)
                        }
                    }
                }
            }
            .fullScreenCover(item: $viewerRequest) { req in
                DiaryPhotoViewerSheet(request: req)
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        focusedField = nil
                        dismissDiaryKeyboard()
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        for tempName in addedTempFileNames {
                            DiaryPhotoStore.deleteLocalFile(fileName: tempName)
                        }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        dismissDiaryKeyboard()
                        diaryStore.createBackdatedEntry(
                            dayKey: targetDayKey,
                            text: text,
                            mood: splitTags(moodText),
                            topics: splitTags(topicsText),
                            people: splitTags(peopleText),
                            photos: photos
                        )
                        dismiss()
                    }
                    .disabled(!canSave || isAddingPhotos)
                }
            }
        }
    }

    private func appendPhotoData(_ dataItems: [Data], pasteNotice: String?) {
        guard !dataItems.isEmpty else {
            isAddingPhotos = false
            photoPasteNotice = pasteNotice
            return
        }
        isAddingPhotos = true
        photoPasteNotice = pasteNotice
        let initialState: DiaryPhotoUploadState = diaryStore.ossConfig.isConfigured ? .pending : .localOnly
        Task {
            var added: [DiaryPhoto] = []
            var failCount = 0
            for data in dataItems {
                if let photo = try? await DiaryPhotoStore.saveCompressed(data: data, initialState: initialState) {
                    added.append(photo)
                } else {
                    failCount += 1
                }
            }
            let finalAdded = added
            let finalFailCount = failCount
            await MainActor.run {
                isAddingPhotos = false
                if !finalAdded.isEmpty {
                    photos.append(contentsOf: finalAdded)
                    addedTempFileNames.append(contentsOf: finalAdded.map(\.localFileName))
                }
                if let pasteNotice, !pasteNotice.isEmpty {
                    photoPasteNotice = finalFailCount > 0 ? "\(pasteNotice)（另 \(finalFailCount) 张读取或压缩失败）" : pasteNotice
                } else if finalFailCount > 0 {
                    photoPasteNotice = "有 \(finalFailCount) 张照片读取或压缩失败"
                } else {
                    photoPasteNotice = nil
                }
            }
        }
    }

    private func splitTags(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet(charactersIn: "、,， "))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
