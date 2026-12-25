import SwiftUI
import Charts
import PhotosUI
import UIKit


// MARK: - Chat bookkeeping (AI assistant with voice input + hold-to-speak)

struct ChatMessage: Identifiable {
    let id = UUID()
    var fromUser: Bool
    var text: String
    var image: UIImage?
    var bill: ParsedBill?
    var recorded = false
    var targetTxId: UUID? = nil   // When non-nil, confirms an update to an already-recorded transaction
    var isSuperseded = false      // Marked true when a newer correction card replaces this unrecorded draft
    var asrFallbackNotice: String? = nil
}

/// 对话气泡文字：UITextView 原生文本选择（长按出选择手柄 + 系统菜单：拷贝/全选等），
/// SwiftUI Text 的 .textSelection 在气泡里只有拷贝，满足不了选字需求。
struct SelectableChatText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.font = .preferredFont(forTextStyle: .body)
        tv.textColor = .label
        tv.dataDetectorTypes = []
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text { tv.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width * 0.7
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: min(size.width, width), height: size.height)
    }
}

struct ChatView: View {
    @EnvironmentObject var store: LedgerStore
    @ObservedObject private var modeStore = AIModeStore.shared
    @Environment(\.dismiss) private var dismiss
    var showCloseButton: Bool = false

    @StateObject private var voice = VoiceHoldController()
    @StateObject private var clipboardMonitor = ClipboardImageMonitor()
    @State private var messages: [ChatMessage] = [
        ChatMessage(fromUser: false, text: "说一句花了多少，或发张照片。记错了直接补充更正。")
    ]
    @State private var input = ""
    @State private var pickerItem: PhotosPickerItem?
    @State private var pendingImage: UIImage?
    @State private var pendingImageData: Data?
    @State private var pasteNotice: String?
    @State private var pasteNoticeTask: Task<Void, Never>?
    @State private var busy = false
    @State private var busyLabel = "识别中…"
    @State private var lastRecordedTxId: UUID?
    @State private var pendingAudio: DiaryPendingAudio?
    @State private var asrFallbackBanner: String?
    @State private var dismissedFallbackBanner: String?
    @State private var showMicPermissionAlert = false
    @State private var cardEditTarget: ChatCardEditTarget?
    @State private var cardCategoryTarget: ChatCardEditTarget?
    @State private var cardDateTarget: ChatCardEditTarget?
    @State private var inputFocused = false
    @Namespace private var chatComposerNS

    private var hasTextOrPhoto: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pendingImage != nil
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(messages) { msg in
                                bubble(msg).id(msg.id)
                            }
                            if busy {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text(busyLabel)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .appGlassSurface(cornerRadius: 16)
                                .id("chat-busy-row")
                            }
                        }
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: messages.count) { _, _ in
                        if let last = messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    .onChange(of: busy) { _, isBusy in
                        if isBusy {
                            withAnimation { proxy.scrollTo("chat-busy-row", anchor: .bottom) }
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

                        if let pending = pendingAudio {
                            PendingAudioRetryBanner(
                                pending: pending,
                                onRetry: { retryPendingAudio() },
                                onDiscard: { discardPendingAudio() }
                            )
                            .padding(.horizontal, 12)
                            .opacity(voice.isUIActive ? 0 : 1)
                            .allowsHitTesting(!voice.isUIActive)
                            .accessibilityHidden(voice.isUIActive)
                        }

                        if let notice = pasteNotice, !notice.isEmpty, pendingImage == nil {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text(notice)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Button("关闭") { clearPasteNotice() }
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

                        if let img = pendingImage {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(uiImage: img).resizable().scaledToFill()
                                        .frame(width: 44, height: 44).clipped().cornerRadius(8)
                                    Text("已选照片，可补充说明后发送").font(.footnote).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("去掉") {
                                        pendingImage = nil
                                        pendingImageData = nil
                                        pickerItem = nil
                                        clearPasteNotice()
                                    }
                                }
                                if let notice = pasteNotice, !notice.isEmpty {
                                    HStack(spacing: 4) {
                                        Image(systemName: "info.circle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                        Text(notice)
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .appGlassSurface(cornerRadius: 14)
                            .padding(.horizontal, 12)
                            .opacity(voice.isUIActive ? 0 : 1)
                            .allowsHitTesting(!voice.isUIActive)
                            .accessibilityHidden(voice.isUIActive)
                        }

                        if clipboardMonitor.hasImage && !voice.isUIActive && !busy {
                            ClipboardImagePasteChip(
                                maxCount: ImagePasteLimits.chatMaxImages,
                                limitLabel: "对话记账",
                                onPasteBatch: { applyPastedBatch($0) }
                            )
                            .padding(.horizontal, 12)
                        }

                        HStack(alignment: .bottom, spacing: 8) {
                            VoiceMicButton(
                                controller: voice,
                                isDisabled: busy,
                                size: 40,
                                hitSize: 40,
                                hideVisuals: voice.isUIActive
                            )

                            ZStack {
                                if !voice.isUIActive {
                                    PasteableInputTextView(
                                        placeholder: "输入或按住说话",
                                        text: $input,
                                        isFocused: $inputFocused,
                                        maxLines: 5,
                                        minHeight: 40,
                                        submitOnReturn: true,
                                        accessibilityLabelText: "对话记账输入框",
                                        pasteLimit: ImagePasteLimits.chatMaxImages,
                                        pasteLimitLabel: "对话记账",
                                        onSubmit: { send() },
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
                                    isEnabled: !inputFocused && !voice.isUIActive && input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                    isDisabled: busy
                                )
                            }

                            if !voice.isUIActive {
                                AppGlassGroup(spacing: 8) {
                                    HStack(spacing: 8) {
                                        PhotosPicker(selection: $pickerItem, matching: .images) {
                                            Image(systemName: "photo.badge.plus")
                                                .font(.system(size: 16, weight: .medium))
                                                .foregroundStyle(AppGlassTheme.centerAccent)
                                                .frame(width: 40, height: 40)
                                                .contentShape(Circle())
                                        }
                                        .appGlassControl(in: Circle(), interactive: true)
                                        .appGlassID("chat_photo", in: chatComposerNS)
                                        .disabled(busy)
                                        .accessibilityLabel("选择照片")

                                        if hasTextOrPhoto {
                                            Button { send() } label: {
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
                                            .appGlassID("chat_send", in: chatComposerNS)
                                            .appGlassMatchedTransition()
                                            .disabled(busy)
                                            .accessibilityLabel("发送")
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
            .navigationTitle("对话记账")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showCloseButton {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") {
                            voice.handleDisappear()
                            dismiss()
                        }
                    }
                }
                if modeStore.mode == .saver {
                    ToolbarItem(placement: .topBarTrailing) {
                        Text("省钱 · 本地")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AIMode.saver.tint)
                    }
                }
            }
            .onAppear {
                voice.configure(
                    beforeStart: {
                        if inputFocused {
                            inputFocused = false
                            dismissKeyboard()
                        }
                        return true
                    },
                    onTapToFocus: { inputFocused = true },
                    onClipReady: { clip in processAudioClip(clip) },
                    onPermissionDenied: { showMicPermissionAlert = true },
                    onError: { msg in messages.append(ChatMessage(fromUser: false, text: msg)) }
                )
            }
            .onDisappear {
                voice.handleDisappear()
                pasteNoticeTask?.cancel()
                pasteNoticeTask = nil
            }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        await MainActor.run {
                            applySelectedImage(data: data, image: img)
                        }
                    }
                }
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
            .sheet(item: $cardEditTarget) { target in
                if let idx = messages.firstIndex(where: { $0.id == target.messageId }),
                   let currentBill = messages[idx].bill {
                    ChatBillCardEditSheet(
                        bill: currentBill,
                        initialFocus: target.initialFocus
                    ) { updated in
                        if let liveIdx = messages.firstIndex(where: { $0.id == target.messageId }) {
                            messages[liveIdx].bill = updated
                        }
                    }
                }
            }
            .sheet(item: $cardCategoryTarget) { target in
                if let idx = messages.firstIndex(where: { $0.id == target.messageId }),
                   let currentBill = messages[idx].bill {
                    CategoryPickerSheet(
                        type: currentBill.type,
                        selection: Binding(
                            get: {
                                messages.first(where: { $0.id == target.messageId })?.bill?.category ?? currentBill.category
                            },
                            set: { nextCat in
                                if let liveIdx = messages.firstIndex(where: { $0.id == target.messageId }) {
                                    messages[liveIdx].bill?.category = nextCat
                                }
                            }
                        )
                    )
                }
            }
            .sheet(item: $cardDateTarget) { target in
                if let idx = messages.firstIndex(where: { $0.id == target.messageId }),
                   let currentBill = messages[idx].bill {
                    BillDatePickerSheet(
                        date: Binding(
                            get: {
                                messages.first(where: { $0.id == target.messageId })?.bill?.date ?? currentBill.date
                            },
                            set: { nextDate in
                                if let liveIdx = messages.firstIndex(where: { $0.id == target.messageId }) {
                                    messages[liveIdx].bill?.date = nextDate
                                }
                            }
                        ),
                        title: "修改账单时间"
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func bubble(_ msg: ChatMessage) -> some View {
        HStack {
            if msg.fromUser { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 8) {
                if let img = msg.image {
                    Image(uiImage: img).resizable().scaledToFit()
                        .frame(maxWidth: 220).cornerRadius(10)
                }
                if let notice = msg.asrFallbackNotice, !notice.isEmpty, notice != asrFallbackBanner {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                if !msg.text.isEmpty { SelectableChatText(text: msg.text) }
                if let bill = msg.bill, let cents = bill.amountCents {
                    Divider()
                    let labelNote = bill.product
                    let editable = !msg.recorded && !msg.isSuperseded
                    if editable {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Button {
                                    cardEditTarget = ChatCardEditTarget(messageId: msg.id, initialFocus: .amount)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(bill.type.rawValue)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(bill.type == .income ? Color.green : AppGlassTheme.centerAccent)
                                        Text(yuan(Double(cents) / 100))
                                            .font(.subheadline.weight(.bold))
                                            .monospacedDigit()
                                            .foregroundStyle(.primary)
                                        Image(systemName: "pencil")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("编辑金额，当前 \(bill.type.rawValue) \(yuan(Double(cents) / 100))")

                                Button {
                                    cardCategoryTarget = ChatCardEditTarget(messageId: msg.id, initialFocus: nil)
                                } label: {
                                    HStack(spacing: 5) {
                                        CategoryIconBadge(category: bill.category, type: bill.type, size: 20)
                                        Text(CategoryHierarchy.displayPath(bill.category, type: bill.type))
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("编辑分类，当前 \(bill.category)")
                            }

                            Button {
                                cardEditTarget = ChatCardEditTarget(messageId: msg.id, initialFocus: .note)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.pencil")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(labelNote.isEmpty ? (bill.merchant.isEmpty ? "点按添加备注" : bill.merchant) : (bill.merchant.isEmpty ? labelNote : "\(labelNote) · \(bill.merchant)"))
                                        .font(.caption)
                                        .foregroundStyle(labelNote.isEmpty && bill.merchant.isEmpty ? .tertiary : .secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("编辑备注")

                            Button {
                                cardDateTarget = ChatCardEditTarget(messageId: msg.id, initialFocus: nil)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "calendar")
                                        .font(.caption2)
                                        .foregroundStyle(AppGlassTheme.centerAccent)
                                    Text(shortDateTime(bill.date))
                                        .font(.caption.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(.primary)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.045), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("编辑时间，当前 \(shortDateTime(bill.date))")
                        }
                    } else {
                        HStack(spacing: 8) {
                            CategoryIconBadge(category: bill.category, type: bill.type, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(bill.type.rawValue) \(yuan(Double(cents) / 100)) · \(bill.category)\(bill.merchant.isEmpty ? "" : " · " + bill.merchant)")
                                    .font(.subheadline.weight(.semibold))
                                if !labelNote.isEmpty {
                                    Text("备注：\(labelNote)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Text(shortDateTime(bill.date))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if msg.recorded {
                        Label(msg.targetTxId != nil ? "已更新上一笔" : "已记账", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).font(.footnote)
                    } else if msg.isSuperseded {
                        Text("已由新确认卡取代")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(msg.targetTxId != nil ? "确认更正上一笔" : "记上这一笔") { record(msg) }
                            .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                    }
                }
            }
            .padding(12)
            .appGlassSurface(
                cornerRadius: 16,
                tint: msg.fromUser ? AppGlassTheme.centerAccent : nil,
                borderTint: msg.fromUser ? AppGlassTheme.centerAccent : nil
            )
            if !msg.fromUser { Spacer(minLength: 40) }
        }
    }

    private func processAudioClip(_ clip: DiaryRecordedClip) {
        busy = true
        busyLabel = modeStore.mode == .saver ? "正在离线转写…" : "正在转写语音…"
        Task {
            await runChatASR(fileURL: clip.fileURL, durationSec: clip.durationSec, isRetry: false)
        }
    }

    private func retryPendingAudio() {
        guard var pending = pendingAudio, !pending.isRetrying, !busy else { return }
        pending.isRetrying = true
        pendingAudio = pending
        let fileURL = pending.fileURL
        let durationSec = pending.durationSec
        busy = true
        busyLabel = modeStore.mode == .saver ? "正在离线转写…" : "正在转写语音…"
        Task {
            await runChatASR(fileURL: fileURL, durationSec: durationSec, isRetry: true)
        }
    }

    private func discardPendingAudio() {
        if let pending = pendingAudio {
            DiaryRecorder.deleteFile(pending.fileURL)
            pendingAudio = nil
        }
    }

    private func runChatASR(fileURL: URL, durationSec: TimeInterval, isRetry: Bool) async {
        do {
            let asr = try await DiaryAI.transcribe(fileURL: fileURL)
            DiaryRecorder.deleteFile(fileURL)
            let transcript = asr.text.trimmingCharacters(in: .whitespacesAndNewlines)
            await MainActor.run {
                if isRetry || pendingAudio?.fileURL == fileURL {
                    pendingAudio = nil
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
                guard !transcript.isEmpty else {
                    busy = false
                    busyLabel = "识别中…"
                    messages.append(ChatMessage(fromUser: false, text: "没听清有效内容，请再说一次或改用打字。", asrFallbackNotice: asr.fallbackNotice))
                    return
                }
                submitMessage(text: transcript, image: nil, asrFallbackNotice: asr.fallbackNotice)
            }
        } catch {
            let keptURL = isRetry ? fileURL : DiaryRecorder.persistForRetry(fileURL)
            await MainActor.run {
                busy = false
                busyLabel = "识别中…"
                pendingAudio = DiaryPendingAudio(
                    fileURL: keptURL,
                    durationSec: durationSec,
                    errorMessage: error.localizedDescription,
                    isRetrying: false
                )
                if let err = error as? DiaryAIError,
                   case .asrFallbackFailed(let reason, _) = err,
                   ASRStatusStore.shared.shouldNotifyFallback(reason) {
                    Notifier.send(title: reason.notificationTitle, body: err.localizedDescription)
                }
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    private func applySelectedImage(data: Data, image: UIImage) {
        pendingImageData = data
        pendingImage = image
    }

    private func applyPastedBatch(_ batch: ImagePasteBatch) {
        guard !busy else { return }
        if let firstData = batch.images.first, let img = UIImage(data: firstData) {
            pickerItem = nil
            applySelectedImage(data: firstData, image: img)
            if let notice = batch.notice, !notice.isEmpty {
                showPasteNotice(notice)
            } else {
                clearPasteNotice()
            }
        } else if let notice = batch.notice, !notice.isEmpty {
            showPasteNotice(notice)
        } else if batch.totalFound > 0 {
            showPasteNotice("未能读取剪贴板中的图片，请重试")
        }
    }

    private func showPasteNotice(_ text: String) {
        pasteNoticeTask?.cancel()
        pasteNotice = text
        pasteNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            if pasteNotice == text {
                pasteNotice = nil
            }
        }
    }

    private func clearPasteNotice() {
        pasteNoticeTask?.cancel()
        pasteNoticeTask = nil
        pasteNotice = nil
    }

    private func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let img = pendingImage
        let imgData = pendingImageData
        guard !text.isEmpty || img != nil else { return }
        // Resign first so a Chinese IME composition cannot write the sent
        // text back into the field after it is cleared (seen with photo+text).
        inputFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        input = ""
        pendingImage = nil
        pendingImageData = nil
        pickerItem = nil
        clearPasteNotice()
        DispatchQueue.main.async { input = "" }
        submitMessage(text: text, image: img, imageData: imgData, asrFallbackNotice: nil)
    }

    private func submitMessage(text: String, image img: UIImage?, imageData: Data? = nil, asrFallbackNotice: String?) {
        messages.append(ChatMessage(fromUser: true, text: text, image: img))
        busy = true
        busyLabel = (img != nil && AIModeStore.current.allowsInteractiveAI) ? "AI 看图识别中…" : "识别中…"
        Task {
            // 1) Check context-aware correction intent first (text-only)
            let latestCardIdx = messages.lastIndex(where: { !$0.fromUser && $0.bill != nil && !$0.isSuperseded })
            let hasPrevContext = (img == nil) && (latestCardIdx != nil || lastRecordedTxId != nil)
            let prevBaseDate: Date? = {
                if let idx = latestCardIdx, let cardBill = messages[idx].bill { return cardBill.date }
                if let txId = lastRecordedTxId, let tx = store.txs.first(where: { $0.id == txId }) { return tx.date }
                return nil
            }()
            if hasPrevContext, let intent = ChatCorrection.detect(text, hasPreviousContext: true, baseDate: prevBaseDate) {
                let previousBill: ParsedBill?
                let targetExistingTxId: UUID?
                if let idx = latestCardIdx, let cardBill = messages[idx].bill {
                    previousBill = cardBill
                    targetExistingTxId = messages[idx].recorded ? (messages[idx].targetTxId ?? lastRecordedTxId) : nil
                } else if let txId = lastRecordedTxId, let tx = store.txs.first(where: { $0.id == txId }) {
                    previousBill = ParsedBill(
                        amountCents: tx.amountCents,
                        merchant: tx.merchant,
                        platform: tx.platform,
                        category: tx.category,
                        type: tx.type,
                        date: tx.date,
                        paymentMethod: "",
                        product: tx.note
                    )
                    targetExistingTxId = txId
                } else {
                    previousBill = nil
                    targetExistingTxId = nil
                }

                if let previousBill {
                    let (corrected, summary) = await AIParser.parseChatCorrection(intent: intent, previous: previousBill)
                    await MainActor.run {
                        busy = false
                        if let idx = latestCardIdx, !messages[idx].recorded {
                            messages[idx].isSuperseded = true
                        }
                        messages.append(ChatMessage(
                            fromUser: false,
                            text: summary,
                            bill: corrected,
                            recorded: false,
                            targetTxId: targetExistingTxId,
                            asrFallbackNotice: asrFallbackNotice
                        ))
                    }
                    return
                }
            }

            let history = messages.suffix(8).map { ($0.fromUser ? "用户：" : "助手：") + $0.text }

            // 2) Photo attachment path: direct multimodal image parsing; OCR runs ONLY as local fallback.
            if let img {
                let mode = AIModeStore.current
                if mode == .saver {
                    var combined = text
                    let ocr = await OCR.recognize(img)
                    if !ocr.isEmpty { combined += (combined.isEmpty ? "" : "\n照片文字：\n") + ocr }
                    let (localBill, _) = BillParser.parseChatLocal(combined, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                    await MainActor.run {
                        busy = false
                        busyLabel = "识别中…"
                        if localBill.amountCents != nil {
                            messages.append(ChatMessage(
                                fromUser: false,
                                text: "省钱模式未调用 AI，已用本地 OCR 兜底，请核对：",
                                bill: localBill,
                                asrFallbackNotice: asrFallbackNotice
                            ))
                        } else {
                            messages.append(ChatMessage(
                                fromUser: false,
                                text: "省钱模式未调用 AI，已用本地 OCR 兜底但未识别出金额，请再说清楚花了多少。",
                                asrFallbackNotice: asrFallbackNotice
                            ))
                        }
                    }
                    return
                }

                let compressed: CompressedScreenshotImage?
                if let imageData, !imageData.isEmpty {
                    compressed = ScreenshotImageStore.compress(data: imageData)
                } else {
                    compressed = ScreenshotImageStore.compress(image: img)
                }

                if let compressed {
                    let result = await AIParser.parseImageOutcome(
                        imageData: compressed.data,
                        mimeType: compressed.mimeType,
                        userText: text,
                        history: history,
                        chat: true,
                        mode: mode
                    )
                    if result.outcome == .aiSuccess, result.bill.amountCents != nil {
                        await MainActor.run {
                            busy = false
                            busyLabel = "识别中…"
                            messages.append(ChatMessage(
                                fromUser: false,
                                text: "识别到这一笔，确认没问题就记上：",
                                bill: result.bill,
                                asrFallbackNotice: asrFallbackNotice
                            ))
                        }
                        return
                    }

                    // Fallback to local OCR + local parser while surfacing the explicit reason.
                    var combined = text
                    let ocr = await OCR.recognize(img)
                    if !ocr.isEmpty { combined += (combined.isEmpty ? "" : "\n照片文字：\n") + ocr }
                    let (fallbackBill, _) = BillParser.parseChatLocal(combined, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                    let reasonText: String
                    if result.reasonCode == AIParser.imageUnsupportedReasonCode {
                        reasonText = "\(AIParser.imageUnsupportedMessage)（本次已用本地 OCR 兜底，请核对）"
                    } else {
                        let base = result.warning ?? ScreenshotQueueProcessor.friendlyReason(for: result.reasonCode)
                        reasonText = "\(base)（已用本地 OCR 兜底，请核对）"
                    }
                    await MainActor.run {
                        busy = false
                        busyLabel = "识别中…"
                        if fallbackBill.amountCents != nil {
                            messages.append(ChatMessage(
                                fromUser: false,
                                text: reasonText + "：",
                                bill: fallbackBill,
                                asrFallbackNotice: asrFallbackNotice
                            ))
                        } else {
                            messages.append(ChatMessage(
                                fromUser: false,
                                text: "\(reasonText)\n没识别出金额，请再说清楚花了多少。",
                                asrFallbackNotice: asrFallbackNotice
                            ))
                        }
                    }
                    return
                }

                // Image compression failed -> local OCR fallback.
                var combined = text
                let ocr = await OCR.recognize(img)
                if !ocr.isEmpty { combined += (combined.isEmpty ? "" : "\n照片文字：\n") + ocr }
                let (fallbackBill, _) = BillParser.parseChatLocal(combined, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                await MainActor.run {
                    busy = false
                    busyLabel = "识别中…"
                    if fallbackBill.amountCents != nil {
                        messages.append(ChatMessage(
                            fromUser: false,
                            text: "图片处理失败（已用本地 OCR 兜底，请核对）：",
                            bill: fallbackBill,
                            asrFallbackNotice: asrFallbackNotice
                        ))
                    } else {
                        messages.append(ChatMessage(
                            fromUser: false,
                            text: "图片处理失败，已用本地 OCR 兜底但未识别出金额，请再说清楚花了多少。",
                            asrFallbackNotice: asrFallbackNotice
                        ))
                    }
                }
                return
            }

            // 3) Standard pure-text parsing (unchanged)
            let (bill, aiWarning) = await AIParser.parseChatDetailed(text: text, history: history)
            await MainActor.run {
                busy = false
                busyLabel = "识别中…"
                if bill.amountCents != nil {
                    let prefix = aiWarning.map { "\($0)（已回退本地规则，请核对）：" } ?? "识别到这一笔，确认没问题就记上："
                    messages.append(ChatMessage(fromUser: false, text: prefix, bill: bill, asrFallbackNotice: asrFallbackNotice))
                } else {
                    let tip = aiWarning.map { "\($0)\n" } ?? ""
                    messages.append(ChatMessage(fromUser: false, text: "\(tip)没识别出金额，请再说清楚花了多少。", asrFallbackNotice: asrFallbackNotice))
                }
            }
        }
    }

    private func record(_ msg: ChatMessage) {
        guard let bill = msg.bill, let cents = bill.amountCents else { return }
        let safeNote = bill.product
        let normCat = normalizedCategory(bill.category, type: bill.type)
        if let targetId = msg.targetTxId {
            let saved = store.update(
                id: targetId,
                type: bill.type,
                amountCents: cents,
                category: normCat,
                note: safeNote,
                merchant: bill.merchant,
                date: bill.date
            )
            guard saved else {
                let message = store.txs.contains(where: { $0.id == targetId })
                    ? (store.persistenceError ?? "保存失败，请重试确认")
                    : "原记录已不存在，确认卡已保留，请核对流水"
                messages.append(ChatMessage(fromUser: false, text: message))
                return
            }
            lastRecordedTxId = targetId
        } else {
            let tx = Tx(type: bill.type, amountCents: cents, category: normCat,
                        note: safeNote,
                        merchant: bill.merchant, platform: bill.platform,
                        date: bill.date, source: "chat")
            guard store.add(tx) else {
                messages.append(ChatMessage(fromUser: false, text: store.persistenceError ?? "保存失败，请重试确认"))
                return
            }
            if bill.productNeedsReview {
                PendingReviewStore.shared.enqueueProductPending(tx: tx)
            }
            if bill.needsPendingReview && !bill.matchedUserRule {
                PendingReviewStore.shared.enqueueClassification(
                    tx: tx,
                    suggestedCategory: normCat,
                    reason: bill.pendingReason.isEmpty ? "新商户，请确认分类" : bill.pendingReason,
                    blocksRuleLearning: bill.blocksRuleLearning
                )
            }
            lastRecordedTxId = tx.id
        }
        ServerSync.sync(store: store)
        if let i = messages.firstIndex(where: { $0.id == msg.id }) {
            messages[i].recorded = true
        }
    }
}

// MARK: - Chat Confirmation Card Inline Field Editors

enum ChatBillEditField: Hashable {
    case amount
    case merchant
    case note
    case paymentMethod
}

struct ChatCardEditTarget: Identifiable {
    let id = UUID()
    let messageId: UUID
    let initialFocus: ChatBillEditField?
}

struct ChatBillCardEditSheet: View {
    @EnvironmentObject private var store: LedgerStore
    @Environment(\.dismiss) private var dismiss

    @State private var bill: ParsedBill
    @State private var amountText: String
    @State private var noteText: String
    let initialFocus: ChatBillEditField?
    let onSave: (ParsedBill) -> Void
    @FocusState private var focusedField: ChatBillEditField?

    init(bill: ParsedBill, initialFocus: ChatBillEditField? = nil, onSave: @escaping (ParsedBill) -> Void) {
        _bill = State(initialValue: bill)
        _amountText = State(initialValue: bill.amountCents.map { String(format: "%.2f", Double($0) / 100.0) } ?? "")
        _noteText = State(initialValue: bill.product)
        self.initialFocus = initialFocus
        self.onSave = onSave
    }

    var body: some View {
        let validAmount = parsePositiveAmount(amountText)
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    Picker("类型", selection: $bill.type) {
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
                    .id(ChatBillEditField.amount)

                    CompactCategoryPickerRow(selection: $bill.category, type: bill.type)

                    TextField("商品（流水大字，如盒饭、猫粮）", text: $noteText)
                        .focused($focusedField, equals: .note)
                        .id(ChatBillEditField.note)
                        .submitLabel(.done)
                        .onSubmit { focusedField = nil }

                    TextField("商户/平台（小字，可选）", text: $bill.merchant)
                        .focused($focusedField, equals: .merchant)
                        .id(ChatBillEditField.merchant)

                    if !bill.paymentMethod.isEmpty {
                        TextField("付款方式（可选）", text: $bill.paymentMethod)
                            .focused($focusedField, equals: .paymentMethod)
                            .id(ChatBillEditField.paymentMethod)
                    }

                    DatePicker("时间", selection: $bill.date, displayedComponents: [.date, .hourAndMinute])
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
            .navigationTitle("编辑确认卡")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        focusedField = nil
                        dismissKeyboard()
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let amount = validAmount else { return }
                        var updated = bill
                        updated.amountCents = Int((amount * 100).rounded())
                        updated.product = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.merchant = updated.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(updated)
                        dismiss()
                    }
                    .disabled(validAmount == nil)
                }
            }
            .onChange(of: bill.type) { _, nextType in
                let list = store.categories(for: nextType)
                if !list.contains(bill.category), let first = list.first {
                    bill.category = first
                }
            }
            .onAppear {
                if let initialFocus {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                        focusedField = initialFocus
                    }
                }
            }
        }
    }
}
