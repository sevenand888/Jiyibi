import SwiftUI
import UIKit
import PhotosUI
import AVFoundation

// MARK: - Diary Root Tab

struct DiaryRootView: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @EnvironmentObject var ledgerStore: LedgerStore
    @Namespace private var diarySegmentNS
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                segmentBar
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 8)

                if let fb = diaryStore.feedback {
                    feedbackBanner(fb)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .toastDismissGestures(direction: .up) { diaryStore.clearFeedback() }
                }

                Group {
                    switch diaryStore.selectedSegment {
                    case .record:
                        DiaryRecordView()
                    case .book:
                        DiaryBookView()
                    case .analysis:
                        DiaryAnalysisView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background { AppGlassTheme.canvasBackground }
            .navigationTitle("日记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    syncToolbarButton
                }
            }
            .animation(.spring(duration: 0.28), value: diaryStore.feedback?.id)
            .task {
                await diaryStore.loadIfNeeded()
            }
            .aiSaverModeAlert(featureName: $diaryStore.saverPromptFeature)
        }
    }

    private var segmentBar: some View {
        let segments = DiarySegment.allCases
        // Keep labels outside any GlassEffectContainer and flattened above the glass thumb backing
        // so clear Liquid Glass never refracts or blurs the selected segment text.
        return HStack(spacing: 4) {
            ForEach(segments) { seg in
                let isSelected = diaryStore.selectedSegment == seg
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                        diaryStore.selectedSegment = seg
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(seg.rawValue)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        if seg == .analysis && diaryStore.unreadReportsCount > 0 {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 7, height: 7)
                                .accessibilityLabel("有未读周分析报告")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .foregroundStyle(isSelected ? AppGlassTheme.centerAccent : Color.primary.opacity(colorScheme == .dark ? 0.66 : 0.60))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .compositingGroup()
        .background {
            ZStack {
                AppGlassTrackWell()
                    .zIndex(0)

                AppGlassGroup(spacing: 4) {
                    HStack(spacing: 4) {
                        ForEach(segments) { seg in
                            if diaryStore.selectedSegment == seg {
                                AppGlassSelectedThumb(
                                    shape: Capsule(),
                                    tint: AppGlassTheme.centerAccent,
                                    effectID: "DIARY_SEG_LENS",
                                    namespace: diarySegmentNS
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                Color.clear
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    }
                    .padding(4)
                }
                .allowsHitTesting(false)
                .zIndex(1)
            }
        }
    }

    private var syncToolbarButton: some View {
        Button {
            Task { await diaryStore.syncNow(silent: false) }
        } label: {
            if diaryStore.isSyncing {
                ProgressView().scaleEffect(0.8)
            } else if diaryStore.unsyncedCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(.orange)
                    Text("\(diaryStore.unsyncedCount)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.orange)
                }
            } else {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
        }
        .disabled(diaryStore.isSyncing)
        .accessibilityLabel(diaryStore.isSyncing ? "正在同步日记" : "同步日记与周分析")
    }

    private func feedbackBanner(_ fb: DiaryFeedback) -> some View {
        HStack(spacing: 6) {
            Text(fb.message)
                .font(.footnote.weight(.semibold))
                .multilineTextAlignment(.center)
            Image(systemName: "xmark.circle.fill")
                .font(.caption)
                .opacity(0.75)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .appGlassToast(tint: diaryFeedbackColor(fb.tone))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("点按关闭提示")
    }
}

// MARK: - Segment 1: Record (Today's entries + Confirmation Card + Voice/Text Composer)

struct DiaryRecordView: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @EnvironmentObject var ledgerStore: LedgerStore
    @ObservedObject private var keyboard = KeyboardObserver.shared

    @StateObject private var voice = VoiceHoldController()
    @StateObject private var clipboardMonitor = ClipboardImageMonitor()
    @State private var inputText = ""
    @State private var showPermissionAlert = false
    @State private var showCameraPermissionAlert = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var editingEntry: DiaryEntry?
    @State private var entryToDelete: DiaryEntry?
    @State private var editingBillCandidate: DiaryBillCandidate?
    @State private var photoViewerRequest: DiaryPhotoViewerRequest?
    @State private var showOverwriteTodayDigestConfirm = false
    @State private var inputFocused = false
    @FocusState private var isDraftBodyFocused: Bool
    @Namespace private var diaryComposerNS

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Conflict cards (if any)
                        ForEach(diaryStore.pendingConflicts) { conflict in
                            DiaryConflictBanner(conflict: conflict)
                        }
                        ForEach(diaryStore.pendingDigestConflicts) { conflict in
                            DiaryDigestConflictBanner(conflict: conflict)
                        }

                        // Active processing banner
                        if diaryStore.isProcessing {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(diaryStore.processingLabel.isEmpty ? "处理中…" : diaryStore.processingLabel)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(14)
                            .appGlassSurface(cornerRadius: 16)
                        }

                        // Failed ASR audio retained for retry or discard
                        if let pending = diaryStore.pendingAudio {
                            PendingAudioRetryBanner(
                                pending: pending,
                                onRetry: { diaryStore.retryPendingAudio() },
                                onDiscard: { diaryStore.discardPendingAudio() }
                            )
                        }

                        // Single confirmation gate card (kept non-lazy so TextEditor IME & cursor stay rock-solid)
                        if let draft = diaryStore.activeDraft {
                            DiaryConfirmationCard(
                                draft: draft,
                                isBodyFocused: $isDraftBodyFocused,
                                onTextChange: { diaryStore.updateDraftText($0) },
                                onUnlockText: { diaryStore.unlockDraftTextForAI() },
                                onToggleBill: { diaryStore.toggleDraftBill(id: $0) },
                                onEditBill: { editingBillCandidate = $0 },
                                onRemoveBill: { diaryStore.removeDraftBill(id: $0) },
                                onAddPhoto: { openPhotoPicker() },
                                onPastePhotoBatch: { applyPastedBatch($0) },
                                onRemovePhoto: { diaryStore.removeDraftPhoto(id: $0.id) },
                                onTapPhoto: { idx in
                                    photoViewerRequest = DiaryPhotoViewerRequest(photos: draft.photos, initialIndex: idx)
                                },
                                onConfirm: {
                                    isDraftBodyFocused = false
                                    inputFocused = false
                                    dismissDiaryKeyboard()
                                    diaryStore.confirmActiveDraft()
                                },
                                onDiscard: {
                                    isDraftBodyFocused = false
                                    inputFocused = false
                                    dismissDiaryKeyboard()
                                    diaryStore.discardActiveDraft()
                                }
                            )
                            .id("confirmation-card")
                        }

                        // Today's confirmed entries section
                        todayHeader

                        if !diaryStore.todayEntries.isEmpty || diaryStore.todayDigest != nil {
                            DiaryTodayDigestStrip(
                                onOrganizeTap: {
                                    let todayKey = diaryStore.todayDayKey
                                    if diaryStore.digest(for: todayKey)?.editedManually == true {
                                        showOverwriteTodayDigestConfirm = true
                                    } else {
                                        Task { await diaryStore.organizeDay(todayKey, manual: true, overwriteManual: true) }
                                    }
                                },
                                onOpenBookTap: {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        diaryStore.selectedSegment = .book
                                    }
                                }
                            )
                        }

                        let todayItems = diaryStore.todayEntries
                        if todayItems.isEmpty && diaryStore.activeDraft == nil && diaryStore.pendingAudio == nil {
                            emptyStateCard
                        } else if todayItems.isEmpty {
                            Text("今天还没有已保存的日记")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                ForEach(todayItems) { entry in
                                    DiaryEntryCard(
                                        entry: entry,
                                        linkedTxs: linkedTxs(for: entry),
                                        onEdit: { editingEntry = entry },
                                        onDelete: { entryToDelete = entry },
                                        onTapPhoto: { idx in
                                            photoViewerRequest = DiaryPhotoViewerRequest(photos: entry.photos, initialIndex: idx)
                                        }
                                    )
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, keyboard.isVisible ? 20 : 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: diaryStore.activeDraft?.id) { _, newId in
                    if newId != nil {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("confirmation-card", anchor: .top)
                        }
                    } else {
                        isDraftBodyFocused = false
                    }
                }
                .onChange(of: diaryStore.activeDraft?.revisionCount) { _, newCount in
                    if (newCount ?? 0) > 0 {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("confirmation-card", anchor: .top)
                        }
                    }
                }
                .onChange(of: isDraftBodyFocused) { _, focused in
                    guard focused else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("confirmation-body-editor", anchor: .center)
                        }
                    }
                }
                .onChange(of: inputFocused) { _, focused in
                    guard focused, diaryStore.activeDraft != nil else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("confirmation-card", anchor: .top)
                        }
                    }
                }

                // Hide bottom composer while editing confirmation card body so the body editor
                // and draft hint stay completely unobstructed above the keyboard.
                if !isDraftBodyFocused {
                    composerBar
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, keyboard.isVisible ? 8 : CenterPlusTabBarMetrics.composerClearance)
                }
            }
        }
        .background(KeyboardDismissOnTap())
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 9,
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                var loadedData: [Data] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        loadedData.append(data)
                    }
                }
                let finalLoadedData = loadedData
                await MainActor.run {
                    selectedPhotoItems = []
                    if !finalLoadedData.isEmpty {
                        diaryStore.addPickedPhotoData(finalLoadedData)
                    } else {
                        diaryStore.showFeedback("没能读取选中的照片", tone: .warning)
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            DiaryCameraPicker { image in
                diaryStore.addCapturedPhoto(image)
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(item: $photoViewerRequest) { req in
            DiaryPhotoViewerSheet(request: req)
        }
        .onAppear {
            voice.configure(
                beforeStart: {
                    if inputFocused {
                        inputFocused = false
                        dismissDiaryKeyboard()
                    }
                    return true
                },
                onTapToFocus: { inputFocused = true },
                onClipReady: { clip in diaryStore.processDiaryAudioClip(clip) },
                onPermissionDenied: {
                    showPermissionAlert = true
                    diaryStore.showFeedback(DiaryRecorderError.permissionDenied.localizedDescription, tone: .error)
                },
                onError: { msg in diaryStore.showFeedback(msg, tone: .error) }
            )
        }
        .onDisappear {
            voice.handleDisappear()
        }
        .onChange(of: diaryStore.selectedMainTab) { _, tab in
            if tab != 1 {
                voice.handleDisappear()
            }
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
        .alert("需要相机权限", isPresented: $showCameraPermissionAlert) {
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("好", role: .cancel) {}
        } message: {
            Text("未获得相机权限，请在系统「设置 → 记一笔 → 相机」中允许")
        }
        .sheet(item: $editingEntry) { entry in
            DiaryEntryEditSheet(entry: entry)
        }
        .sheet(item: $editingBillCandidate) { candidate in
            DiaryBillCandidateEditSheet(candidate: candidate) { type, cents, cat, merchant, note in
                diaryStore.updateDraftBill(
                    id: candidate.id,
                    type: type,
                    amountCents: cents,
                    category: cat,
                    merchant: merchant,
                    note: note
                )
            }
        }
        .confirmationDialog(
            "删除这条日记？",
            isPresented: Binding(get: { entryToDelete != nil }, set: { if !$0 { entryToDelete = nil } }),
            titleVisibility: .visible
        ) {
            let hasPhotos = !(entryToDelete?.photos.isEmpty ?? true)
            Button(hasPhotos ? "删除日记与本地照片（保留账单/OSS）" : "删除日记（保留关联账单）", role: .destructive) {
                if let target = entryToDelete {
                    diaryStore.deleteEntry(target)
                }
                entryToDelete = nil
            }
            Button("取消", role: .cancel) { entryToDelete = nil }
        }
        .confirmationDialog(
            "覆盖今天手动编辑的整理稿？",
            isPresented: $showOverwriteTodayDigestConfirm,
            titleVisibility: .visible
        ) {
            Button("确认覆盖并重新生成", role: .destructive) {
                let todayKey = diaryStore.todayDayKey
                Task { await diaryStore.organizeDay(todayKey, manual: true, overwriteManual: true) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("今天的整理稿被你手动修改过，重新生成将用 AI 新结果覆盖整理稿（原稿碎片不会被修改）。")
        }
    }

    private var todayHeader: some View {
        HStack {
            Text("今天 · \(diaryStore.todayDayKey)")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            if !diaryStore.todayEntries.isEmpty {
                Text("\(diaryStore.todayEntries.count) 条碎片")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if diaryStore.dayRolloverHour > 0 {
                Text("凌晨 \(diaryStore.dayRolloverHour):00 前归前一天")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.top, 4)
    }

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "mic.badge.plus")
                .font(.system(size: 36))
                .foregroundStyle(Color.accentColor.opacity(0.8))
            Text("用语音随手记今天")
                .font(.headline)
            Text("点按左侧麦克风持续录音（再点结束），或按住输入框说话（上滑锁定、左滑取消）；也可打字。先出确认卡再保存，没说金额不出现记账。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .appGlassCard(cornerRadius: 20, padding: 0)
    }

    private var hasComposerText: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSendFromComposer: Bool {
        hasComposerText || (diaryStore.activeDraft == nil && !diaryStore.composerPhotos.isEmpty)
    }

    private var composerBar: some View {
        VStack(spacing: 6) {
            if diaryStore.activeDraft != nil {
                HStack(spacing: 4) {
                    Image(systemName: "pencil.line")
                        .font(.caption2)
                    Text("草稿待确认：继续说话或打字可修改内容")
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer()
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 4)
                .opacity(voice.isUIActive ? 0 : 1)
                .accessibilityHidden(voice.isUIActive)
            }

            // Staged photo thumbnails preview before submitting a new draft
            if diaryStore.activeDraft == nil && (!diaryStore.composerPhotos.isEmpty || diaryStore.isAddingPhotos) {
                VStack(alignment: .leading, spacing: 4) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(diaryStore.composerPhotos.enumerated()), id: \.element.id) { idx, photo in
                                DiaryPhotoThumbnailView(
                                    photo: photo,
                                    size: 62,
                                    showUploadBadge: false,
                                    onTap: {
                                        photoViewerRequest = DiaryPhotoViewerRequest(
                                            photos: diaryStore.composerPhotos,
                                            initialIndex: idx
                                        )
                                    },
                                    onRemove: { diaryStore.removeComposerPhoto(id: photo.id) }
                                )
                            }
                            if diaryStore.isAddingPhotos {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.primary.opacity(0.06))
                                    .frame(width: 62, height: 62)
                                    .overlay { ProgressView().scaleEffect(0.8) }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    if !diaryStore.composerPhotos.isEmpty {
                        Text("已选 \(diaryStore.composerPhotos.count) 张（可直接点发送存纯照片）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 4)
                .opacity(voice.isUIActive ? 0 : 1)
                .allowsHitTesting(!voice.isUIActive)
                .accessibilityHidden(voice.isUIActive)
            }

            if clipboardMonitor.hasImage && !voice.isUIActive && !diaryStore.isProcessing && !diaryStore.isAddingPhotos {
                ClipboardImagePasteChip(
                    maxCount: ImagePasteLimits.diaryBatchMaxImages,
                    limitLabel: "日记",
                    onPasteBatch: { applyPastedBatch($0) }
                )
            }

            // Layout: Voice (left) | TextField (middle) | Photo + Send (right).
            // During recording, TextField/placeholder/glass/trailing controls are unmounted so
            // nothing bleeds through `DiaryRecordingBar`, while gesture hosts stay alive.
            HStack(alignment: .bottom, spacing: 6) {
                VoiceMicButton(
                    controller: voice,
                    isDisabled: diaryStore.isProcessing,
                    size: 40,
                    hitSize: 40,
                    hideVisuals: voice.isUIActive
                )

                ZStack {
                    if !voice.isUIActive {
                        PasteableInputTextView(
                            placeholder: diaryStore.activeDraft == nil ? "输入或按住说话" : "输入或按住说话修改草稿",
                            text: $inputText,
                            isFocused: $inputFocused,
                            maxLines: 6,
                            minHeight: 40,
                            submitOnReturn: false,
                            accessibilityLabelText: "日记输入框",
                            pasteLimit: ImagePasteLimits.diaryBatchMaxImages,
                            pasteLimitLabel: "日记",
                            onSubmit: nil,
                            onPasteBatch: { applyPastedBatch($0) }
                        )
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
                        isEnabled: !inputFocused && !voice.isUIActive && inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        isDisabled: diaryStore.isProcessing
                    )
                }

                if !voice.isUIActive {
                    AppGlassGroup(spacing: 6) {
                        HStack(spacing: 6) {
                            photoMenuButton

                            if canSendFromComposer {
                                Button {
                                    sendTextOrPhotos()
                                } label: {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 40, height: 40)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .appGlassControl(
                                    in: Circle(),
                                    tint: AppGlassTheme.centerButtonTint,
                                    tintOpacity: 0.82,
                                    interactive: true,
                                    withShadow: true,
                                    shadowRadius: 6,
                                    shadowY: 2
                                )
                                .appGlassID("diary_send", in: diaryComposerNS)
                                .appGlassMatchedTransition()
                                .disabled(diaryStore.isProcessing || diaryStore.isAddingPhotos)
                                .accessibilityLabel(sendAccessibilityLabel)
                            }
                        }
                    }
                }
            }
            .frame(minHeight: 48, alignment: .center)
            .voiceComposerRecordingOverlay(
                controller: voice,
                barHeight: 48,
                lockAlignment: .bottomLeading,
                spacing: 6
            )
        }
    }

    private func applyPastedBatch(_ batch: ImagePasteBatch) {
        guard !diaryStore.isProcessing && !diaryStore.isAddingPhotos else { return }
        if batch.hasUsableImages {
            diaryStore.addPickedPhotoData(batch.images, pasteNotice: batch.notice)
        } else if let notice = batch.notice, !notice.isEmpty {
            diaryStore.showFeedback(notice, tone: .warning)
        } else if batch.totalFound > 0 {
            diaryStore.showFeedback("未能读取剪贴板中的图片，请重试", tone: .warning)
        }
    }

    private var sendAccessibilityLabel: String {
        if !hasComposerText && !diaryStore.composerPhotos.isEmpty {
            return "生成照片日记草稿"
        }
        return diaryStore.activeDraft == nil ? "整理日记草稿" : "提交改稿"
    }

    @ViewBuilder
    private var photoMenuButton: some View {
        let hasCamera = DiaryCameraPicker.isCameraAvailable
        if hasCamera {
            Menu {
                Button {
                    openPhotoPicker()
                } label: {
                    Label("从相册选择", systemImage: "photo.on.rectangle.angled")
                }
                Button {
                    openCamera()
                } label: {
                    Label("拍照", systemImage: "camera")
                }
            } label: {
                photoButtonLabel
            }
            .disabled(diaryStore.isProcessing || diaryStore.isAddingPhotos)
            .accessibilityLabel("添加照片")
        } else {
            Button {
                openPhotoPicker()
            } label: {
                photoButtonLabel
            }
            .buttonStyle(.plain)
            .disabled(diaryStore.isProcessing || diaryStore.isAddingPhotos)
            .accessibilityLabel("从相册添加照片")
        }
    }

    private var photoButtonLabel: some View {
        ZStack {
            if diaryStore.isAddingPhotos {
                ProgressView().scaleEffect(0.75)
            } else {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(AppGlassTheme.centerAccent)
            }
        }
        .frame(width: 40, height: 40)
        .appGlassControl(in: Circle(), interactive: true)
        .appGlassID("diary_photo", in: diaryComposerNS)
        .contentShape(Circle())
    }

    private func openPhotoPicker() {
        inputFocused = false
        dismissDiaryKeyboard()
        showPhotoPicker = true
    }

    private func openCamera() {
        inputFocused = false
        dismissDiaryKeyboard()
        guard DiaryCameraPicker.isCameraAvailable else { return }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            showCamera = true
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                await MainActor.run {
                    if granted {
                        showCamera = true
                    } else {
                        showCameraPermissionAlert = true
                    }
                }
            }
        case .denied, .restricted:
            showCameraPermissionAlert = true
        @unknown default:
            showCameraPermissionAlert = true
        }
    }

    private func sendTextOrPhotos() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        inputFocused = false
        dismissDiaryKeyboard()
        if !text.isEmpty {
            inputText = ""
            DispatchQueue.main.async { inputText = "" }
            diaryStore.submitDiaryText(text)
        } else if diaryStore.activeDraft == nil && !diaryStore.composerPhotos.isEmpty {
            diaryStore.createPhotoOnlyDraft()
        }
    }

    private func linkedTxs(for entry: DiaryEntry) -> [Tx] {
        guard !entry.linkedTxIds.isEmpty else { return [] }
        let set = Set(entry.linkedTxIds)
        return ledgerStore.txs.filter { set.contains($0.id) }
    }
}
