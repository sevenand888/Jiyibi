import SwiftUI
import UIKit
import PhotosUI
import AVFoundation

// MARK: - Home Compact One-Line Bookkeeping Bar

struct HomeQuickBookkeepingBar: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @Binding var showAdd: Bool
    let onPickScreenshot: () -> Void
    let onExpandChat: () -> Void
    let ocrBusy: Bool

    @StateObject private var voice = VoiceHoldController()
    @State private var quickText = ""
    @State private var permissionDeniedError = false
    @FocusState private var textFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ZStack {
                    if !voice.isUIActive {
                        TextField("输入或按住说话", text: $quickText)
                            .font(.subheadline)
                            .focused($textFocused)
                            .submitLabel(.send)
                            .onSubmit { submitText() }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 36)
                            .background {
                                Color.clear
                                    .appGlassControl(in: Capsule(), interactive: true)
                                    .allowsHitTesting(false)
                            }
                            .accessibilityLabel("一句话记账输入框")
                    } else {
                        Color.clear
                            .frame(height: 36)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 36)
                .overlay {
                    HoldToSpeakInputOverlay(
                        controller: voice,
                        isEnabled: !textFocused && !voice.isUIActive && quickText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        isDisabled: diaryStore.homeIsProcessing
                    )
                }

                if !voice.isUIActive && !quickText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(action: submitText) {
                        Image(systemName: "arrow.up")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .appGlassControl(
                        in: Circle(),
                        tint: AppGlassTheme.centerButtonTint,
                        tintOpacity: 0.82,
                        interactive: true
                    )
                    .disabled(diaryStore.homeIsProcessing)
                    .accessibilityLabel("解析并确认记账")
                } else {
                    VoiceMicButton(
                        controller: voice,
                        isDisabled: diaryStore.homeIsProcessing,
                        size: 34,
                        hitSize: 36,
                        hideVisuals: voice.isUIActive
                    )
                }

                if !voice.isUIActive {
                    AppGlassGroup(spacing: 6) {
                        HStack(spacing: 6) {
                            Button(action: onExpandChat) {
                                Image(systemName: "bubble.left.and.bubble.right")
                                    .font(.subheadline.weight(.medium))
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .appGlassControl(in: Circle(), interactive: true)
                            .accessibilityLabel("展开完整对话记账")

                            Button {
                                showAdd = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .appGlassControl(in: Circle(), interactive: true)
                            .accessibilityLabel("手动记一笔")

                            Button(action: onPickScreenshot) {
                                Group {
                                    if ocrBusy {
                                        ProgressView().scaleEffect(0.75)
                                    } else {
                                        Image(systemName: "camera.viewfinder")
                                            .font(.subheadline.weight(.medium))
                                    }
                                }
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .appGlassControl(in: Circle(), interactive: true)
                            .disabled(ocrBusy)
                            .accessibilityLabel("选账单截图识别")
                        }
                    }
                }
            }
            .frame(minHeight: 44, alignment: .center)
            .voiceComposerRecordingOverlay(
                controller: voice,
                barHeight: 44,
                lockAlignment: .bottomTrailing,
                spacing: 6,
                micToggleStopLeading: false
            )

            if diaryStore.homeIsProcessing {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("正在识别，稍后弹出确认卡…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }

            if let pending = diaryStore.homePendingAudio {
                PendingAudioRetryBanner(
                    pending: pending,
                    onRetry: { diaryStore.retryHomePendingAudio() },
                    onDiscard: { diaryStore.discardHomePendingAudio() }
                )
            } else if let err = diaryStore.homeErrorMessage, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(5)
                    Spacer()
                    if permissionDeniedError {
                        Button("去设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                    Button("关闭") {
                        diaryStore.homeErrorMessage = nil
                        permissionDeniedError = false
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }
        }
        .onAppear {
            voice.configure(
                beforeStart: {
                    if textFocused {
                        textFocused = false
                        dismissDiaryKeyboard()
                    }
                    permissionDeniedError = false
                    diaryStore.homeErrorMessage = nil
                    return true
                },
                onTapToFocus: { textFocused = true },
                onClipReady: { clip in diaryStore.processHomeQuickAudio(clip) },
                onPermissionDenied: {
                    permissionDeniedError = true
                    diaryStore.homeErrorMessage = DiaryRecorderError.permissionDenied.localizedDescription
                },
                onError: { msg in
                    permissionDeniedError = false
                    diaryStore.homeErrorMessage = msg
                }
            )
        }
        .onDisappear {
            voice.handleDisappear()
        }
    }

    private func submitText() {
        let text = quickText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        textFocused = false
        dismissDiaryKeyboard()
        quickText = ""
        DispatchQueue.main.async { quickText = "" }
        diaryStore.submitHomeQuickText(text)
    }
}
