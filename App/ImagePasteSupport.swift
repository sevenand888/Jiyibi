import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Combine

// MARK: - Limits & Value Types

enum ImagePasteLimits {
    /// ChatView holds a single pending attachment (`pendingImage` / `pendingImageData`).
    static let chatMaxImages = 1
    /// Matches `PhotosPicker(..., maxSelectionCount: 9)` in DiaryRecordView & DiaryEntryEditSheet.
    static let diaryBatchMaxImages = 9
}

enum PasteboardContentDecision: Equatable, Sendable {
    case image
    case text
    case none
}

struct ImagePasteBatch: Equatable, Sendable {
    var images: [Data]
    var totalFound: Int
    var limit: Int
    var truncatedCount: Int
    var failedCount: Int
    var notice: String?

    var hasUsableImages: Bool { !images.isEmpty }
}

// MARK: - Apple Official Pasteboard & ItemProvider Helpers

enum ImagePasteSupport {
    /// Ordered with specific encoded formats before generic `public.image`
    /// so original JPEG/PNG/HEIC bytes are preferred over TIFF/re-encoded data.
    static let acceptedTypeIdentifiers: [String] = [
        UTType.heic.identifier,
        UTType.heif.identifier,
        UTType.png.identifier,
        UTType.jpeg.identifier,
        UTType.webP.identifier,
        UTType.gif.identifier,
        UTType.tiff.identifier,
        UTType.image.identifier
    ]

    /// Pure classifier deciding whether a paste action should paste images,
    /// fall through to native text paste, or do nothing.
    static func decidePasteAction(
        hasImages: Bool,
        hasStrings: Bool,
        plainString: String?,
        urlStrings: [String]
    ) -> PasteboardContentDecision {
        guard hasImages else {
            return hasStrings ? .text : .none
        }
        guard hasStrings else {
            return .image
        }
        let trimmed = plainString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return .image
        }
        let normalizedURLs = Set(urlStrings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        if normalizedURLs.contains(trimmed) {
            // Browser "Copy Image" can attach the source URL as plain text alongside image bytes.
            return .image
        }
        // Preserve real text whenever both text and image representations exist (e.g. rich notes).
        return .text
    }

    static func preferredImageTypeIdentifier(in typeIdentifiers: [String]) -> String? {
        for preferred in acceptedTypeIdentifiers {
            if typeIdentifiers.contains(preferred) {
                return preferred
            }
        }
        return typeIdentifiers.first { id in
            guard let ut = UTType(id) else { return false }
            return ut.conforms(to: .image)
        }
    }

    static func slicePlan(rawCount: Int, limit: Int) -> (acceptedCount: Int, truncatedCount: Int) {
        let safeTotal = max(0, rawCount)
        let safeLimit = max(1, limit)
        let accepted = min(safeTotal, safeLimit)
        return (accepted, max(0, safeTotal - accepted))
    }

    static func buildNotice(
        totalFound: Int,
        acceptedCount: Int,
        limit: Int,
        failedCount: Int,
        limitLabel: String
    ) -> String? {
        if acceptedCount == 0 && failedCount > 0 {
            return "未能读取剪贴板中的图片，请重试"
        }
        let (_, truncated) = slicePlan(rawCount: totalFound, limit: limit)
        if truncated > 0 {
            var base: String
            if limit == 1 {
                base = "剪贴板有 \(totalFound) 张图片，\(limitLabel)每次最多 1 张，已粘贴第 1 张"
            } else {
                base = "剪贴板有 \(totalFound) 张图片，单次最多添加 \(limit) 张，已粘贴前 \(limit) 张"
            }
            if failedCount > 0 {
                base += "（另 \(failedCount) 张读取失败）"
            }
            return base
        }
        if failedCount > 0 {
            return "剪贴板中有 \(failedCount) 张图片读取失败，其余已添加"
        }
        return nil
    }

    /// Prompt-free metadata check (never reads pasteboard payload bytes).
    static func hasImage(in pasteboard: UIPasteboard = .general) -> Bool {
        pasteboard.hasImages || pasteboard.contains(pasteboardTypes: acceptedTypeIdentifiers)
    }

    static func encodeUIImage(_ image: UIImage) -> Data? {
        image.pngData() ?? image.jpegData(compressionQuality: 0.92)
    }

    /// Reads up to `maxCount` image items synchronously from `UIPasteboard`.
    /// Call synchronously inside an explicit user-triggered `paste(_:)` action
    /// (or in tests using `UIPasteboard.withUniqueName()`).
    static func readImageData(
        from pasteboard: UIPasteboard = .general,
        maxCount: Int,
        limitLabel: String
    ) -> ImagePasteBatch {
        let safeLimit = max(1, maxCount)
        let count = pasteboard.numberOfItems

        // 1) Inspect item UTI metadata first so items beyond `safeLimit` are never decoded.
        if count > 0, let typeMatrix = pasteboard.types(forItemSet: IndexSet(integersIn: 0..<count)) {
            var matches: [(index: Int, typeID: String)] = []
            for (idx, itemTypes) in typeMatrix.enumerated() {
                if let typeID = preferredImageTypeIdentifier(in: itemTypes) {
                    matches.append((index: idx, typeID: typeID))
                }
            }
            if !matches.isEmpty {
                let totalFound = matches.count
                let (planCount, truncated) = slicePlan(rawCount: totalFound, limit: safeLimit)
                var images: [Data] = []
                var failedCount = 0
                for entry in matches.prefix(planCount) {
                    let set = IndexSet(integer: entry.index)
                    if let data = pasteboard.data(forPasteboardType: entry.typeID, inItemSet: set)?.first,
                       !data.isEmpty {
                        images.append(data)
                    } else if let value = pasteboard.values(forPasteboardType: entry.typeID, inItemSet: set)?.first {
                        if let data = value as? Data, !data.isEmpty {
                            images.append(data)
                        } else if let img = value as? UIImage, let data = encodeUIImage(img), !data.isEmpty {
                            images.append(data)
                        } else {
                            failedCount += 1
                        }
                    } else {
                        failedCount += 1
                    }
                }
                let notice = buildNotice(
                    totalFound: totalFound,
                    acceptedCount: images.count,
                    limit: safeLimit,
                    failedCount: failedCount,
                    limitLabel: limitLabel
                )
                return ImagePasteBatch(
                    images: images,
                    totalFound: totalFound,
                    limit: safeLimit,
                    truncatedCount: truncated,
                    failedCount: failedCount,
                    notice: notice
                )
            }
        }

        // 2) Fallback: iterate `pasteboard.items` picking at most one image representation per item.
        let rawItems = pasteboard.items
        if !rawItems.isEmpty {
            var matchedItems: [(dict: [String: Any], typeID: String)] = []
            for dict in rawItems {
                if let typeID = preferredImageTypeIdentifier(in: Array(dict.keys)) {
                    matchedItems.append((dict: dict, typeID: typeID))
                }
            }
            if !matchedItems.isEmpty {
                let totalFound = matchedItems.count
                let (planCount, truncated) = slicePlan(rawCount: totalFound, limit: safeLimit)
                var images: [Data] = []
                var failedCount = 0
                for entry in matchedItems.prefix(planCount) {
                    let raw = entry.dict[entry.typeID]
                    if let data = raw as? Data, !data.isEmpty {
                        images.append(data)
                    } else if let img = raw as? UIImage, let data = encodeUIImage(img), !data.isEmpty {
                        images.append(data)
                    } else {
                        failedCount += 1
                    }
                }
                let notice = buildNotice(
                    totalFound: totalFound,
                    acceptedCount: images.count,
                    limit: safeLimit,
                    failedCount: failedCount,
                    limitLabel: limitLabel
                )
                return ImagePasteBatch(
                    images: images,
                    totalFound: totalFound,
                    limit: safeLimit,
                    truncatedCount: truncated,
                    failedCount: failedCount,
                    notice: notice
                )
            }
        }

        // 3) Final fallback for lazy `UIImage` representations.
        if let imgs = pasteboard.images, !imgs.isEmpty {
            let totalFound = imgs.count
            let (planCount, truncated) = slicePlan(rawCount: totalFound, limit: safeLimit)
            var images: [Data] = []
            var failedCount = 0
            for img in imgs.prefix(planCount) {
                if let data = encodeUIImage(img), !data.isEmpty {
                    images.append(data)
                } else {
                    failedCount += 1
                }
            }
            let notice = buildNotice(
                totalFound: totalFound,
                acceptedCount: images.count,
                limit: safeLimit,
                failedCount: failedCount,
                limitLabel: limitLabel
            )
            return ImagePasteBatch(
                images: images,
                totalFound: totalFound,
                limit: safeLimit,
                truncatedCount: truncated,
                failedCount: failedCount,
                notice: notice
            )
        }

        return ImagePasteBatch(
            images: [],
            totalFound: 0,
            limit: safeLimit,
            truncatedCount: 0,
            failedCount: 0,
            notice: nil
        )
    }

    /// Loads up to `maxCount` images asynchronously from `[NSItemProvider]`
    /// (used by SwiftUI `PasteButton` and UIKit `paste(itemProviders:)`).
    static func loadImageData(
        from providers: [NSItemProvider],
        maxCount: Int,
        limitLabel: String
    ) async -> ImagePasteBatch {
        let safeLimit = max(1, maxCount)
        let imageProviders: [(provider: NSItemProvider, typeID: String)] = providers.compactMap { provider in
            if let preferred = preferredImageTypeIdentifier(in: provider.registeredTypeIdentifiers) {
                return (provider, preferred)
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                return (provider, UTType.image.identifier)
            }
            return nil
        }

        let totalFound = imageProviders.count
        let (planCount, truncated) = slicePlan(rawCount: totalFound, limit: safeLimit)
        var images: [Data] = []
        var failedCount = 0

        for entry in imageProviders.prefix(planCount) {
            if let data = await loadData(from: entry.provider, typeIdentifier: entry.typeID), !data.isEmpty {
                images.append(data)
            } else if let img = await loadUIImage(from: entry.provider),
                      let data = encodeUIImage(img), !data.isEmpty {
                images.append(data)
            } else {
                failedCount += 1
            }
        }

        let notice = buildNotice(
            totalFound: totalFound,
            acceptedCount: images.count,
            limit: safeLimit,
            failedCount: failedCount,
            limitLabel: limitLabel
        )
        return ImagePasteBatch(
            images: images,
            totalFound: totalFound,
            limit: safeLimit,
            truncatedCount: truncated,
            failedCount: failedCount,
            notice: notice
        )
    }

    private static func loadData(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            let finish: (Data?) -> Void = { result in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: result)
            }
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                finish(data)
            }
        }
    }

    private static func loadUIImage(from provider: NSItemProvider) async -> UIImage? {
        guard provider.canLoadObject(ofClass: UIImage.self) else { return nil }
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            let finish: (UIImage?) -> Void = { result in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: result)
            }
            _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                finish(object as? UIImage)
            }
        }
    }
}

// MARK: - Prompt-Free Clipboard Image Monitor

@MainActor
final class ClipboardImageMonitor: ObservableObject {
    @Published private(set) var hasImage: Bool = false

    private var cancellables: Set<AnyCancellable> = []

    init() {
        refresh()
        NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
            .store(in: &cancellables)
    }

    func refresh() {
        let next = ImagePasteSupport.hasImage(in: .general)
        if hasImage != next {
            hasImage = next
        }
    }
}

// MARK: - Official System PasteButton Strip (No iOS Paste Permission Alert)

struct ClipboardImagePasteChip: View {
    let maxCount: Int
    let limitLabel: String
    var onBeforePaste: (() -> Void)? = nil
    let onPasteBatch: (ImagePasteBatch) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "photo.on.rectangle")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppGlassTheme.centerAccent)
            Text("剪贴板有图片")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            PasteButton(supportedContentTypes: [.image]) { providers in
                onBeforePaste?()
                Task {
                    let batch = await ImagePasteSupport.loadImageData(
                        from: providers,
                        maxCount: maxCount,
                        limitLabel: limitLabel
                    )
                    await MainActor.run {
                        onPasteBatch(batch)
                    }
                }
            }
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(AppGlassTheme.centerAccent)
            .accessibilityLabel("粘贴剪贴板图片")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .background {
            Color.clear
                .appGlassControl(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    material: .regular,
                    interactive: true
                )
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Multi-line Composer Sizing Metrics (Pure & Testable)

enum PasteableInputMetrics {
    struct LayoutResult: Equatable, Sendable {
        let width: CGFloat
        let height: CGFloat
        let measuredHeight: CGFloat
        let singleLineHeight: CGFloat
        let maxHeight: CGFloat
        let shouldScroll: Bool
    }

    static let defaultFallbackWidth: CGFloat = 240
    static let minMeasuredWidth: CGFloat = 44

    /// Always returns a finite positive measurement width. Never leaks `nil`, `0`, `NaN`, or `.infinity`
    /// into TextKit measurement (which otherwise collapses wrapped multi-line text onto a single line).
    static func resolvedMeasureWidth(
        proposedWidth: CGFloat?,
        currentBoundsWidth: CGFloat,
        fallbackWidth: CGFloat = defaultFallbackWidth,
        minWidth: CGFloat = minMeasuredWidth
    ) -> CGFloat {
        if let proposedWidth, proposedWidth.isFinite, proposedWidth > 0 {
            return max(minWidth, proposedWidth)
        }
        if currentBoundsWidth.isFinite, currentBoundsWidth > minWidth {
            return currentBoundsWidth
        }
        return max(minWidth, fallbackWidth)
    }

    static func singleLineHeight(lineHeight: CGFloat, verticalInset: CGFloat, minHeight: CGFloat) -> CGFloat {
        max(minHeight, ceil(max(0, lineHeight) + max(0, verticalInset)))
    }

    static func maxHeight(lineHeight: CGFloat, verticalInset: CGFloat, maxLines: Int) -> CGFloat {
        let lines = CGFloat(max(1, maxLines))
        return ceil(max(0, lineHeight) * lines + max(0, verticalInset))
    }

    static func computeLayout(
        proposedWidth: CGFloat?,
        currentBoundsWidth: CGFloat,
        measuredContentHeight: CGFloat,
        lineHeight: CGFloat,
        verticalInset: CGFloat,
        minHeight: CGFloat,
        maxLines: Int
    ) -> LayoutResult {
        let single = singleLineHeight(lineHeight: lineHeight, verticalInset: verticalInset, minHeight: minHeight)
        let cap = max(single, maxHeight(lineHeight: lineHeight, verticalInset: verticalInset, maxLines: maxLines))

        // During SwiftUI HStack's minimum-width flexibility probe (`proposal.width == 0`), return the
        // minimum single-line height so probing never inflates row height measurements.
        if let proposedWidth, proposedWidth.isFinite, proposedWidth <= 0 {
            return LayoutResult(
                width: minMeasuredWidth,
                height: single,
                measuredHeight: single,
                singleLineHeight: single,
                maxHeight: cap,
                shouldScroll: false
            )
        }

        let measureWidth = resolvedMeasureWidth(
            proposedWidth: proposedWidth,
            currentBoundsWidth: currentBoundsWidth
        )
        let safeMeasured = measuredContentHeight.isFinite ? max(0, measuredContentHeight) : single
        let roundedMeasured = ceil(safeMeasured)
        let clamped = min(max(roundedMeasured, single), cap)
        let shouldScroll = safeMeasured > cap + 0.5
        return LayoutResult(
            width: measureWidth,
            height: clamped,
            measuredHeight: safeMeasured,
            singleLineHeight: single,
            maxHeight: cap,
            shouldScroll: shouldScroll
        )
    }

    /// Computes wrapped text height using NSAttributedString boundingRect (pure Foundation/UIKit,
    /// avoids touching `UITextView.layoutManager` which forces a TextKit 1 downgrade on iOS 17–26).
    static func measureTextHeight(
        text: String,
        font: UIFont,
        containerWidth: CGFloat,
        textContainerInset: UIEdgeInsets,
        lineFragmentPadding: CGFloat
    ) -> CGFloat {
        let verticalInset = textContainerInset.top + textContainerInset.bottom
        if text.isEmpty {
            return ceil(font.lineHeight + verticalInset)
        }
        let availableWidth = max(
            1,
            containerWidth - textContainerInset.left - textContainerInset.right - 2 * lineFragmentPadding
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph
        ]
        let nsText = text as NSString
        let bounds = nsText.boundingRect(
            with: CGSize(width: availableWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs,
            context: nil
        )
        let hasTrailingNewline = text.hasSuffix("\n") || text.hasSuffix("\r")
        let trailingExtra: CGFloat = hasTrailingNewline ? font.lineHeight : 0
        return ceil(bounds.height + trailingExtra + verticalInset)
    }
}

// MARK: - Native UITextView With Official Image Paste Support

final class PasteableUITextView: UITextView {
    var pasteLimit: Int = ImagePasteLimits.chatMaxImages
    var pasteLimitLabel: String = "对话记账"
    var onPasteBatch: ((ImagePasteBatch) -> Void)?
    var configuredMinHeight: CGFloat = 40
    var configuredMaxLines: Int = 5
    private(set) var shouldAllowScroll: Bool = false
    private var lastLayoutSize: CGSize = .zero

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configurePasteSupport()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configurePasteSupport()
    }

    private func configurePasteSupport() {
        // Plain-text composer: keep rich formatting out while accepting images via UIPasteConfiguration.
        allowsEditingTextAttributes = false
        pasteConfiguration = UIPasteConfiguration(forAccepting: UIImage.self)
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = false
        bounces = false
        showsVerticalScrollIndicator = false
        clipsToBounds = true
        textContainer.widthTracksTextView = true
        textContainer.maximumNumberOfLines = 0
        textContainer.lineBreakMode = .byWordWrapping
    }

    /// Computes wrapped content height at a finite width without triggering TextKit 1 fallback
    /// or letting stale `bounds.width` / `.infinity` probes clip multi-line text.
    func measuredFittingHeight(forWidth width: CGFloat) -> CGFloat {
        let effectiveFont = font ?? .preferredFont(forTextStyle: .body)
        let verticalInset = textContainerInset.top + textContainerInset.bottom
        let currentText = text ?? ""
        if currentText.isEmpty && (attributedText?.length ?? 0) == 0 {
            return ceil(effectiveFont.lineHeight + verticalInset)
        }

        let boundingHeight = PasteableInputMetrics.measureTextHeight(
            text: currentText,
            font: effectiveFont,
            containerWidth: width,
            textContainerInset: textContainerInset,
            lineFragmentPadding: textContainer.lineFragmentPadding
        )

        // When live bounds match the proposed width, reconcile with TextKit 2's own `sizeThatFits`
        // so CJK/emoji kerning or marked Pinyin text can never wrap one line taller than measured.
        if bounds.width.isFinite && bounds.width > 0 && abs(bounds.width - width) <= 1.0 {
            let uiKitHeight = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            if uiKitHeight.isFinite && uiKitHeight > 0 {
                return max(boundingHeight, ceil(uiKitHeight))
            }
        }
        return boundingHeight
    }

    func applyScrollBehavior(shouldScroll: Bool) {
        shouldAllowScroll = shouldScroll
        if !isScrollEnabled {
            isScrollEnabled = true
        }
        alwaysBounceVertical = false
        bounces = shouldScroll
        showsVerticalScrollIndicator = shouldScroll
        if !shouldScroll && contentOffset != .zero {
            setContentOffset(.zero, animated: false)
        }
    }

    func ensureCaretVisible() {
        guard window != nil else { return }
        guard shouldAllowScroll else {
            if contentOffset != .zero {
                setContentOffset(.zero, animated: false)
            }
            return
        }
        guard isFirstResponder else { return }
        if let range = selectedTextRange {
            var rect = caretRect(for: range.end)
            if rect.isNull || rect.isInfinite {
                scrollRangeToVisible(selectedRange)
                return
            }
            rect = rect.insetBy(dx: 0, dy: -4)
            scrollRectToVisible(rect, animated: false)
        } else {
            scrollRangeToVisible(selectedRange)
        }
    }

    func syncScrollBehavior(forWidth width: CGFloat) {
        let effectiveFont = font ?? .preferredFont(forTextStyle: .body)
        let verticalInset = textContainerInset.top + textContainerInset.bottom
        let measured = measuredFittingHeight(forWidth: width)
        let layout = PasteableInputMetrics.computeLayout(
            proposedWidth: width,
            currentBoundsWidth: bounds.width,
            measuredContentHeight: measured,
            lineHeight: effectiveFont.lineHeight,
            verticalInset: verticalInset,
            minHeight: configuredMinHeight,
            maxLines: configuredMaxLines
        )
        applyScrollBehavior(shouldScroll: layout.shouldScroll)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let sizeChanged = bounds.size != lastLayoutSize
        if sizeChanged {
            lastLayoutSize = bounds.size
            if bounds.width > PasteableInputMetrics.minMeasuredWidth {
                syncScrollBehavior(forWidth: bounds.width)
            }
            if !shouldAllowScroll {
                if contentOffset != .zero {
                    setContentOffset(.zero, animated: false)
                }
            } else if isFirstResponder {
                ensureCaretVisible()
            }
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) {
            if super.canPerformAction(action, withSender: sender) {
                return true
            }
            if ImagePasteSupport.hasImage(in: .general) {
                return true
            }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        if super.canPaste(itemProviders) {
            return true
        }
        return itemProviders.contains {
            ImagePasteSupport.preferredImageTypeIdentifier(in: $0.registeredTypeIdentifiers) != nil
                || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
    }

    override func paste(_ sender: Any?) {
        handlePaste(from: .general) {
            super.paste(sender)
        }
    }

    func handlePaste(from pb: UIPasteboard, fallbackTextPaste: () -> Void) {
        let hasImg = ImagePasteSupport.hasImage(in: pb)
        guard hasImg else {
            // Fast path: pure text paste goes directly through UIKit without extra reads.
            fallbackTextPaste()
            return
        }

        let hasStr = pb.hasStrings
        let plainString: String? = hasStr ? pb.string : nil
        let urlStrings: [String] = hasStr ? (pb.urls?.map(\.absoluteString) ?? []) : []
        let decision = ImagePasteSupport.decidePasteAction(
            hasImages: hasImg,
            hasStrings: hasStr,
            plainString: plainString,
            urlStrings: urlStrings
        )

        guard decision == .image else {
            fallbackTextPaste()
            return
        }

        let batch = ImagePasteSupport.readImageData(
            from: pb,
            maxCount: pasteLimit,
            limitLabel: pasteLimitLabel
        )
        if !batch.hasUsableImages && batch.failedCount == 0 && hasStr {
            // Never silently swallow a paste action when text is available.
            fallbackTextPaste()
            return
        }
        onPasteBatch?(batch)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        let hasTextProvider = itemProviders.contains { provider in
            let hasImg = ImagePasteSupport.preferredImageTypeIdentifier(in: provider.registeredTypeIdentifiers) != nil
                || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            if hasImg { return false }
            return provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
                || provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
                || provider.hasItemConformingToTypeIdentifier(UTType.text.identifier)
        }
        let hasImageProvider = itemProviders.contains {
            ImagePasteSupport.preferredImageTypeIdentifier(in: $0.registeredTypeIdentifiers) != nil
                || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        guard hasImageProvider && !hasTextProvider else {
            super.paste(itemProviders: itemProviders)
            return
        }

        let limit = pasteLimit
        let label = pasteLimitLabel
        Task { [weak self] in
            let batch = await ImagePasteSupport.loadImageData(
                from: itemProviders,
                maxCount: limit,
                limitLabel: label
            )
            await MainActor.run {
                self?.onPasteBatch?(batch)
            }
        }
    }
}

struct PasteableInputTextView: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    var maxLines: Int = 5
    var minHeight: CGFloat = 40
    var submitOnReturn: Bool = false
    var accessibilityLabelText: String = "输入框"
    let pasteLimit: Int
    let pasteLimitLabel: String
    var onSubmit: (() -> Void)? = nil
    let onPasteBatch: (ImagePasteBatch) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(Color(uiColor: .placeholderText))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(minHeight: minHeight, alignment: .leading)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            PasteableInputTextViewRepresentable(
                text: $text,
                isFocused: $isFocused,
                maxLines: maxLines,
                minHeight: minHeight,
                submitOnReturn: submitOnReturn,
                accessibilityLabelText: accessibilityLabelText,
                pasteLimit: pasteLimit,
                pasteLimitLabel: pasteLimitLabel,
                onSubmit: onSubmit,
                onPasteBatch: onPasteBatch
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct PasteableInputTextViewRepresentable: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let maxLines: Int
    let minHeight: CGFloat
    let submitOnReturn: Bool
    let accessibilityLabelText: String
    let pasteLimit: Int
    let pasteLimitLabel: String
    let onSubmit: (() -> Void)?
    let onPasteBatch: (ImagePasteBatch) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> PasteableUITextView {
        let tv = PasteableUITextView()
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.font = .preferredFont(forTextStyle: .body)
        tv.adjustsFontForContentSizeCategory = true
        tv.textColor = .label
        tv.tintColor = UIColor(named: "AccentColor")
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainerInset = UIEdgeInsets(top: 9, left: 14, bottom: 9, right: 14)
        tv.returnKeyType = submitOnReturn ? .send : .default
        tv.enablesReturnKeyAutomatically = false
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentCompressionResistancePriority(.required, for: .vertical)
        tv.setContentHuggingPriority(.defaultHigh, for: .vertical)
        tv.applyScrollBehavior(shouldScroll: false)
        tv.accessibilityLabel = accessibilityLabelText
        tv.pasteLimit = pasteLimit
        tv.pasteLimitLabel = pasteLimitLabel
        tv.configuredMinHeight = minHeight
        tv.configuredMaxLines = maxLines
        tv.onPasteBatch = { [weak coordinator = context.coordinator] batch in
            coordinator?.parent.onPasteBatch(batch)
        }
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: PasteableUITextView, context: Context) {
        context.coordinator.parent = self
        uiView.pasteLimit = pasteLimit
        uiView.pasteLimitLabel = pasteLimitLabel
        uiView.configuredMinHeight = minHeight
        uiView.configuredMaxLines = maxLines
        uiView.returnKeyType = submitOnReturn ? .send : .default
        uiView.accessibilityLabel = accessibilityLabelText
        uiView.onPasteBatch = { [weak coordinator = context.coordinator] batch in
            coordinator?.parent.onPasteBatch(batch)
        }

        // Preserve Chinese Pinyin markedTextRange composition unless SwiftUI cleared
        // an unfocused field (e.g. right after send()). Also never overwrite active
        // typing with an echo/stale value from SwiftUI's async update cycle.
        let canClearUnfocused = text.isEmpty && !isFocused && !uiView.isFirstResponder
        let isEchoWhileEditing = uiView.isFirstResponder && text == context.coordinator.lastEmittedText
        if uiView.text != text && (uiView.markedTextRange == nil || canClearUnfocused) && !isEchoWhileEditing {
            let previousText = uiView.text ?? ""
            let previousRange = uiView.selectedRange
            uiView.text = text
            context.coordinator.lastEmittedText = text
            let maxLoc = (text as NSString).length
            let nextLoc: Int
            if previousText.isEmpty && !text.isEmpty && previousRange.location == 0 {
                nextLoc = maxLoc
            } else {
                nextLoc = min(previousRange.location, maxLoc)
            }
            uiView.selectedRange = NSRange(location: nextLoc, length: 0)
            if text.isEmpty {
                uiView.applyScrollBehavior(shouldScroll: false)
            }
            uiView.invalidateIntrinsicContentSize()
        } else if uiView.text == text {
            context.coordinator.lastEmittedText = text
        }

        if uiView.bounds.width > PasteableInputMetrics.minMeasuredWidth {
            uiView.syncScrollBehavior(forWidth: uiView.bounds.width)
        }

        let desiredFocused = isFocused
        if uiView.isFirstResponder != desiredFocused {
            DispatchQueue.main.async {
                guard uiView.window != nil else { return }
                let latestDesired = context.coordinator.parent.isFocused
                if latestDesired && !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                } else if !latestDesired && uiView.isFirstResponder {
                    uiView.resignFirstResponder()
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteableUITextView, context: Context) -> CGSize? {
        let font = uiView.font ?? .preferredFont(forTextStyle: .body)
        let verticalInsets = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        let measureWidth = PasteableInputMetrics.resolvedMeasureWidth(
            proposedWidth: proposal.width,
            currentBoundsWidth: uiView.bounds.width
        )
        let measured = uiView.measuredFittingHeight(forWidth: measureWidth)
        let layout = PasteableInputMetrics.computeLayout(
            proposedWidth: proposal.width,
            currentBoundsWidth: uiView.bounds.width,
            measuredContentHeight: measured,
            lineHeight: font.lineHeight,
            verticalInset: verticalInsets,
            minHeight: minHeight,
            maxLines: maxLines
        )

        if uiView.shouldAllowScroll != layout.shouldScroll {
            let shouldScroll = layout.shouldScroll
            DispatchQueue.main.async {
                guard uiView.shouldAllowScroll != shouldScroll else { return }
                uiView.applyScrollBehavior(shouldScroll: shouldScroll)
                if shouldScroll && uiView.isFirstResponder {
                    uiView.ensureCaretVisible()
                }
            }
        }
        return CGSize(width: layout.width, height: layout.height)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PasteableInputTextViewRepresentable
        var lastEmittedText: String

        init(parent: PasteableInputTextViewRepresentable) {
            self.parent = parent
            self.lastEmittedText = parent.text
        }

        func textViewDidChange(_ textView: UITextView) {
            let next = textView.text ?? ""
            lastEmittedText = next
            if parent.text != next {
                parent.text = next
            }
            textView.invalidateIntrinsicContentSize()
            DispatchQueue.main.async { [weak textView] in
                (textView as? PasteableUITextView)?.ensureCaretVisible()
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            DispatchQueue.main.async { [weak textView] in
                (textView as? PasteableUITextView)?.ensureCaretVisible()
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isFocused = true
                }
            }
            DispatchQueue.main.async { [weak textView] in
                (textView as? PasteableUITextView)?.ensureCaretVisible()
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isFocused = false
                }
            }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if parent.submitOnReturn,
               textView.markedTextRange == nil,
               text == "\n" {
                parent.onSubmit?()
                return false
            }
            return true
        }
    }
}
