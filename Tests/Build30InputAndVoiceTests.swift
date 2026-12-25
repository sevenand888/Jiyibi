// Build 30 : multi-line input height/scroll/caret regression tests
// + real UIHostingController rendering & PNG snapshot capture for visual verification.
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Bookkeeping

struct Build30InputAndVoiceTests {
    private let syntheticSample = "今天记录一段示例文字，检查输入区域增长以及换行和光标位置"

    @Test func resolvedMeasureWidthNeverLeaksInfinityZeroOrNaN() {
        #expect(PasteableInputMetrics.resolvedMeasureWidth(proposedWidth: .infinity, currentBoundsWidth: 227) == 227)
        #expect(PasteableInputMetrics.resolvedMeasureWidth(proposedWidth: .infinity, currentBoundsWidth: 0) == 240)
        #expect(PasteableInputMetrics.resolvedMeasureWidth(proposedWidth: .nan, currentBoundsWidth: 210) == 210)
        #expect(PasteableInputMetrics.resolvedMeasureWidth(proposedWidth: nil, currentBoundsWidth: 198) == 198)
        #expect(PasteableInputMetrics.resolvedMeasureWidth(proposedWidth: 20, currentBoundsWidth: 200) == 44)
        #expect(PasteableInputMetrics.resolvedMeasureWidth(proposedWidth: 228, currentBoundsWidth: 0) == 228)
    }

    @Test func layoutGrowsToMaxLinesThenCapsAndEnablesScrolling() {
        let font = UIFont.preferredFont(forTextStyle: .body)
        let inset = UIEdgeInsets(top: 9, left: 14, bottom: 9, right: 14)
        let vInset = inset.top + inset.bottom
        let minH: CGFloat = 40
        let maxLines = 6
        let cap = PasteableInputMetrics.maxHeight(lineHeight: font.lineHeight, verticalInset: vInset, maxLines: maxLines)

        // Probe with proposal.width == 0 returns single-line height.
        let zeroProbe = PasteableInputMetrics.computeLayout(
            proposedWidth: 0,
            currentBoundsWidth: 220,
            measuredContentHeight: 180,
            lineHeight: font.lineHeight,
            verticalInset: vInset,
            minHeight: minH,
            maxLines: maxLines
        )
        #expect(zeroProbe.height == minH)
        #expect(!zeroProbe.shouldScroll)

        // Empty / 1-line text stays at single-line height (~40-41pt for PingFang SC body font) without scrolling.
        let oneLine = PasteableInputMetrics.measureTextHeight(
            text: "今天天气真好",
            font: font,
            containerWidth: 220,
            textContainerInset: inset,
            lineFragmentPadding: 0
        )
        let oneLineLayout = PasteableInputMetrics.computeLayout(
            proposedWidth: 220,
            currentBoundsWidth: 220,
            measuredContentHeight: oneLine,
            lineHeight: font.lineHeight,
            verticalInset: vInset,
            minHeight: minH,
            maxLines: maxLines
        )
        #expect(oneLineLayout.height >= minH && oneLineLayout.height <= minH + 4)
        #expect(!oneLineLayout.shouldScroll)

        // The synthetic sentence wraps onto multiple lines at 220pt and grows past 40pt.
        let syntheticHeight = PasteableInputMetrics.measureTextHeight(
            text: syntheticSample,
            font: font,
            containerWidth: 220,
            textContainerInset: inset,
            lineFragmentPadding: 0
        )
        let syntheticLayout = PasteableInputMetrics.computeLayout(
            proposedWidth: 220,
            currentBoundsWidth: 220,
            measuredContentHeight: syntheticHeight,
            lineHeight: font.lineHeight,
            verticalInset: vInset,
            minHeight: minH,
            maxLines: maxLines
        )
        #expect(syntheticLayout.height > minH + 14)
        #expect(syntheticLayout.height <= cap)
        #expect(!syntheticLayout.shouldScroll)

        // Even if SwiftUI probes `.infinity`, measurement uses finite width and still grows!
        let infLayout = PasteableInputMetrics.computeLayout(
            proposedWidth: .infinity,
            currentBoundsWidth: 220,
            measuredContentHeight: syntheticHeight,
            lineHeight: font.lineHeight,
            verticalInset: vInset,
            minHeight: minH,
            maxLines: maxLines
        )
        #expect(infLayout.width == 220)
        #expect(infLayout.height == syntheticLayout.height)

        // Trailing newline adds one line immediately.
        let baseHeight = PasteableInputMetrics.measureTextHeight(
            text: "第一行",
            font: font,
            containerWidth: 220,
            textContainerInset: inset,
            lineFragmentPadding: 0
        )
        let withNewline = PasteableInputMetrics.measureTextHeight(
            text: "第一行\n",
            font: font,
            containerWidth: 220,
            textContainerInset: inset,
            lineFragmentPadding: 0
        )
        #expect(withNewline >= baseHeight + font.lineHeight - 1.0)

        // 10 lines exceed 6-line cap -> clamped to `cap` and `shouldScroll == true`.
        let tenLines = (1...10).map { "第 \($0) 行日记记录内容测试滚动与光标可见" }.joined(separator: "\n")
        let tenHeight = PasteableInputMetrics.measureTextHeight(
            text: tenLines,
            font: font,
            containerWidth: 220,
            textContainerInset: inset,
            lineFragmentPadding: 0
        )
        let tenLayout = PasteableInputMetrics.computeLayout(
            proposedWidth: 220,
            currentBoundsWidth: 220,
            measuredContentHeight: tenHeight,
            lineHeight: font.lineHeight,
            verticalInset: vInset,
            minHeight: minH,
            maxLines: maxLines
        )
        #expect(tenLayout.height == cap)
        #expect(tenLayout.shouldScroll)
    }

    @Test @MainActor func hostedPasteableInputGrowsForSyntheticSampleAndScrollsPastMaxLines() throws {
        let outputDir = FileManager.default.temporaryDirectory.appendingPathComponent("build30-screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        func makeTestWindow(size: CGSize) -> UIWindow {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
                ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let window: UIWindow
            if let scene {
                window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: size)
            } else {
                window = UIWindow(frame: CGRect(origin: .zero, size: size))
            }
            window.windowLevel = .normal + 1
            return window
        }

        func snapshotWindow(_ window: UIWindow, to url: URL) {
            let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
            let img = renderer.image { ctx in
                if !window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) {
                    window.layer.render(in: ctx.cgContext)
                }
            }
            if let png = img.pngData() {
                try? png.write(to: url)
            }
        }

        func measureAndSnapshot(
            name: String,
            text: String,
            maxLines: Int = 6,
            placeholder: String = "输入或按住说话",
            showMicButton: Bool = true
        ) throws -> (composerHeight: CGFloat, textView: PasteableUITextView?) {
            struct ComposerFixture: View {
                @State var text: String
                @State var focused = false
                let maxLines: Int
                let placeholder: String
                let showMicButton: Bool
                @StateObject private var voice = VoiceHoldController()

                var body: some View {
                    VStack {
                        Spacer()
                        HStack(alignment: .bottom, spacing: 6) {
                            if showMicButton {
                                VoiceMicButton(controller: voice, isDisabled: false, size: 40, hitSize: 40)
                            }
                            PasteableInputTextView(
                                placeholder: placeholder,
                                text: $text,
                                isFocused: $focused,
                                maxLines: maxLines,
                                minHeight: 40,
                                submitOnReturn: false,
                                accessibilityLabelText: "日记输入框",
                                pasteLimit: 9,
                                pasteLimitLabel: "日记",
                                onSubmit: nil,
                                onPasteBatch: { _ in }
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
                            Image(systemName: "photo.badge.plus")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(AppGlassTheme.centerAccent)
                                .frame(width: 40, height: 40)
                                .appGlassControl(in: Circle(), interactive: true)
                            if !text.isEmpty {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .appGlassControl(
                                        in: Circle(),
                                        tint: AppGlassTheme.centerButtonTint,
                                        tintOpacity: 0.82,
                                        interactive: true
                                    )
                            }
                        }
                        .frame(minHeight: 48, alignment: .center)
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .padding(.bottom, 28)
                    }
                    .frame(width: 393, height: 320, alignment: .bottom)
                    .background(AppGlassTheme.canvasBackground)
                    .ignoresSafeArea()
                }
            }

            let view = ComposerFixture(
                text: text,
                maxLines: maxLines,
                placeholder: placeholder,
                showMicButton: showMicButton
            )
            let host = UIHostingController(rootView: view)
            host.safeAreaRegions = []
            let window = makeTestWindow(size: CGSize(width: 393, height: 320))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))

            func findTextView(in root: UIView) -> PasteableUITextView? {
                if let tv = root as? PasteableUITextView { return tv }
                for sub in root.subviews {
                    if let hit = findTextView(in: sub) { return hit }
                }
                return nil
            }
            let tv = findTextView(in: host.view)
            snapshotWindow(window, to: outputDir.appendingPathComponent("\(name).png"))
            let height = tv?.bounds.height ?? 0
            print("[build30] \(name): textViewWidth=\(tv?.bounds.width ?? 0) height=\(height) shouldScroll=\(tv?.shouldAllowScroll ?? false) indicator=\(tv?.showsVerticalScrollIndicator ?? false) contentHeight=\(tv?.contentSize.height ?? 0)")
            window.isHidden = true
            window.rootViewController = nil
            return (height, tv)
        }

        let single = try measureAndSnapshot(name: "diary-composer-1line-empty", text: "")
        let synthetic = try measureAndSnapshot(name: "diary-composer-synthetic-multiline", text: syntheticSample)
        let overflowText = (1...8).map { "第\($0)行：今天下午测试多行输入框自动长高到六行上限后内部滚动" }.joined(separator: "\n")
        let overflow = try measureAndSnapshot(name: "diary-composer-8lines-capped", text: overflowText)
        let chatMulti = try measureAndSnapshot(name: "chat-composer-synthetic-multiline", text: syntheticSample, maxLines: 5)

        // Verify scrolled-to-end state keeps the last line and caret fully visible without clipping.
        let overflowEndHost = UIHostingController(rootView: VStack {
            Spacer()
            PasteableInputTextView(
                placeholder: "输入或按住说话",
                text: .constant(overflowText),
                isFocused: .constant(false),
                maxLines: 6,
                minHeight: 40,
                submitOnReturn: false,
                accessibilityLabelText: "日记输入框",
                pasteLimit: 9,
                pasteLimitLabel: "日记",
                onSubmit: nil,
                onPasteBatch: { _ in }
            )
            .frame(width: 231)
            .background {
                Color.clear
                    .appGlassControl(
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous),
                        material: .regular,
                        interactive: true
                    )
                    .allowsHitTesting(false)
            }
            .padding(.bottom, 28)
        }
        .frame(width: 393, height: 220, alignment: .bottom)
        .background(AppGlassTheme.canvasBackground)
        .ignoresSafeArea())
        overflowEndHost.safeAreaRegions = []
        let endWindow = makeTestWindow(size: CGSize(width: 393, height: 220))
        endWindow.rootViewController = overflowEndHost
        endWindow.makeKeyAndVisible()
        overflowEndHost.view.frame = endWindow.bounds
        overflowEndHost.view.setNeedsLayout()
        overflowEndHost.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        func findAnyTextView(in root: UIView) -> PasteableUITextView? {
            if let tv = root as? PasteableUITextView { return tv }
            for sub in root.subviews {
                if let hit = findAnyTextView(in: sub) { return hit }
            }
            return nil
        }
        if let tv = findAnyTextView(in: overflowEndHost.view) {
            let bottomY = max(0, tv.contentSize.height - tv.bounds.height)
            tv.setContentOffset(CGPoint(x: 0, y: bottomY), animated: false)
            tv.flashScrollIndicators()
            print("[build30] diary-composer-8lines-scrolled-end: boundsH=\(tv.bounds.height) contentH=\(tv.contentSize.height) offsetY=\(tv.contentOffset.y)")
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        snapshotWindow(endWindow, to: outputDir.appendingPathComponent("diary-composer-8lines-scrolled-end.png"))
        endWindow.isHidden = true
        endWindow.rootViewController = nil

        let font = UIFont.preferredFont(forTextStyle: .body)
        let cap6 = PasteableInputMetrics.maxHeight(lineHeight: font.lineHeight, verticalInset: 18, maxLines: 6)
        let cap5 = PasteableInputMetrics.maxHeight(lineHeight: font.lineHeight, verticalInset: 18, maxLines: 5)

        #expect(single.composerHeight >= 40 && single.composerHeight <= 42)
        #expect(synthetic.composerHeight >= 70 && synthetic.composerHeight <= cap6)
        #expect(synthetic.textView?.shouldAllowScroll == false)
        #expect(overflow.composerHeight >= cap6 - 1 && overflow.composerHeight <= cap6 + 1)
        #expect(overflow.textView?.shouldAllowScroll == true)
        #expect(overflow.textView?.isScrollEnabled == true)
        #expect(overflow.textView?.showsVerticalScrollIndicator == true)
        #expect(chatMulti.composerHeight >= 70 && chatMulti.composerHeight <= cap5)

        // Snapshot FinanceAgentView native vertical TextField (lineLimit 1...5) with the user's sample.
        struct FinanceComposerFixture: View {
            @State var text: String
            var body: some View {
                VStack {
                    Spacer()
                    HStack(alignment: .bottom, spacing: 8) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(AppGlassTheme.centerAccent)
                            .frame(width: 40, height: 40)
                            .appGlassControl(in: Circle(), interactive: true)
                        TextField("输入问题或按住说话", text: $text, axis: .vertical)
                            .lineLimit(1...5)
                            .font(.body)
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
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .appGlassControl(
                                in: Circle(),
                                tint: AppGlassTheme.centerButtonTint,
                                tintOpacity: 0.82,
                                interactive: true
                            )
                    }
                    .frame(minHeight: 48, alignment: .center)
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .padding(.bottom, 28)
                }
                .frame(width: 393, height: 240, alignment: .bottom)
                .background(AppGlassTheme.canvasBackground)
                .ignoresSafeArea()
            }
        }
        let financeHost = UIHostingController(rootView: FinanceComposerFixture(text: syntheticSample))
        financeHost.safeAreaRegions = []
        let financeWindow = makeTestWindow(size: CGSize(width: 393, height: 240))
        financeWindow.rootViewController = financeHost
        financeWindow.makeKeyAndVisible()
        financeHost.view.frame = financeWindow.bounds
        financeHost.view.setNeedsLayout()
        financeHost.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        snapshotWindow(financeWindow, to: outputDir.appendingPathComponent("finance-composer-multiline.png"))
        financeWindow.isHidden = true
        financeWindow.rootViewController = nil

        // Snapshot tap-to-record hands-free bar started from the left mic button vs hold-to-talk bar.
        let sampleWave: [CGFloat] = [0.2, 0.45, 0.72, 0.55, 0.9, 0.6, 0.35, 0.8, 0.5, 0.25, 0.65, 0.92, 0.7, 0.4, 0.55, 0.75, 0.35, 0.6, 0.28, 0.42]
        let micVoice = VoiceHoldController()
        micVoice.configureForScreenshotPreview(
            state: .locked,
            isLockedViaMicToggle: true,
            elapsedSec: 5.4,
            waveform: sampleWave
        )
        let micBarHost = UIHostingController(
            rootView: VStack(spacing: 12) {
                Text("左侧麦克风点按常录态（再点红色方块结束，或点取消）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DiaryRecordingBar(controller: micVoice, barHeight: 48, micToggleStopLeading: true)
                    .padding(.horizontal, 12)
            }
            .padding(.bottom, 16)
            .frame(width: 393, height: 140)
            .background(AppGlassTheme.canvasBackground)
            .ignoresSafeArea()
        )
        micBarHost.safeAreaRegions = []
        let barWindow = makeTestWindow(size: CGSize(width: 393, height: 140))
        barWindow.rootViewController = micBarHost
        barWindow.makeKeyAndVisible()
        micBarHost.view.frame = barWindow.bounds
        micBarHost.view.setNeedsLayout()
        micBarHost.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        snapshotWindow(barWindow, to: outputDir.appendingPathComponent("mic-toggle-recording-bar.png"))
        barWindow.isHidden = true
        barWindow.rootViewController = nil

        // Snapshot DiaryConfirmationCard with multi-line body (bfc3e22 regression check).
        struct ConfirmationCardFixture: View {
            let draft: DiaryDraft
            @FocusState private var isBodyFocused: Bool
            var body: some View {
                DiaryConfirmationCard(
                    draft: draft,
                    isBodyFocused: $isBodyFocused,
                    onTextChange: { _ in },
                    onUnlockText: {},
                    onToggleBill: { _ in },
                    onEditBill: { _ in },
                    onRemoveBill: { _ in },
                    onAddPhoto: {},
                    onPastePhotoBatch: nil,
                    onRemovePhoto: { _ in },
                    onTapPhoto: { _ in },
                    onConfirm: {},
                    onDiscard: {}
                )
                .padding(16)
                .frame(width: 393, height: 520, alignment: .top)
                .background(AppGlassTheme.canvasBackground)
            }
        }
        let sampleDraft = DiaryDraft(
            id: UUID(),
            dayKey: "2026-12-25",
            source: .text,
            rawText: syntheticSample,
            diaryText: "第一行：\(syntheticSample)\n第二行：打到两行以上自动长高，文字上下完整显示不裁切。\n第三行：超出上限后内部滚动，光标始终可见。\n第四行：点击完成按钮保留正文内容。",
            summary: "今天记录了多行输入测试与界面优化体验",
            mood: ["开心"],
            topics: ["开发"],
            people: ["the user"]
        )
        let cardHost = UIHostingController(rootView: ConfirmationCardFixture(draft: sampleDraft))
        let cardWindow = makeTestWindow(size: CGSize(width: 393, height: 520))
        cardWindow.rootViewController = cardHost
        cardWindow.makeKeyAndVisible()
        cardHost.view.frame = cardWindow.bounds
        cardHost.view.setNeedsLayout()
        cardHost.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        snapshotWindow(cardWindow, to: outputDir.appendingPathComponent("diary-confirmation-card.png"))
        cardWindow.isHidden = true
        cardWindow.rootViewController = nil
    }
}
