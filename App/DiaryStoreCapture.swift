import Foundation
import Combine
import UIKit
import UserNotifications
import Network

extension DiaryStore {
    // MARK: - Text Submission (New Draft or Multi-turn Revision)

    func submitDiaryText(_ rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isProcessing else { return }

        // Local command interception runs before AI/network/storage
        let cmd = DiaryCommandRouter.classify(trimmed, hasActiveDraft: activeDraft != nil)
        switch cmd {
        case .discardDraft:
            discardActiveDraft(reason: "已按指令丢弃草稿，未保存任何内容")
            return
        case .deleteLastConfirmed:
            deleteMostRecentEntry()
            return
        case .none:
            break
        }

        Task {
            await processUnderstanding(rawText: trimmed, source: .text)
        }
    }

    // MARK: - Voice Recording Processing (ASR -> Understanding / Revision)

    func processDiaryAudioClip(_ clip: DiaryRecordedClip) {
        Task {
            await runDiaryASRAndUnderstand(
                fileURL: clip.fileURL,
                durationSec: clip.durationSec,
                isRetry: false
            )
        }
    }

    func retryPendingAudio() {
        guard var pending = pendingAudio, !pending.isRetrying, !isProcessing else { return }
        pending.isRetrying = true
        pendingAudio = pending
        let fileURL = pending.fileURL
        let durationSec = pending.durationSec
        Task {
            await runDiaryASRAndUnderstand(
                fileURL: fileURL,
                durationSec: durationSec,
                isRetry: true
            )
        }
    }

    func discardPendingAudio() {
        if let pending = pendingAudio {
            DiaryRecorder.deleteFile(pending.fileURL)
            pendingAudio = nil
        }
        showFeedback("已丢弃未转写录音", tone: .info)
    }

    private func runDiaryASRAndUnderstand(fileURL: URL, durationSec: TimeInterval, isRetry: Bool) async {
        isProcessing = true
        if AIModeStore.current == .saver {
            processingLabel = "正在用苹果离线识别转写…"
        } else {
            let asrLabel = AIParser.effectiveASRProvider()?.displayName
            processingLabel = asrLabel.map { "正在用\($0)转写语音…" } ?? "正在转写语音…"
        }
        defer {
            isProcessing = false
            processingLabel = ""
        }

        do {
            let asr = try await DiaryAI.transcribe(fileURL: fileURL)
            let transcript = asr.text.trimmingCharacters(in: .whitespacesAndNewlines)

            // Transcription succeeded — remove temp/retry audio file right away
            DiaryRecorder.deleteFile(fileURL)
            if isRetry || pendingAudio?.fileURL == fileURL {
                pendingAudio = nil
            }

            // Always keep fallback status active in Settings and draft cards;
            // deduplicate repeated toast/notification banners per fallback reason until Qwen recovers.
            if let notice = asr.fallbackNotice, !notice.isEmpty {
                if let reason = asr.fallbackReason {
                    if ASRStatusStore.shared.shouldShowFallbackToast(reason) {
                        showFeedback(notice, tone: .warning)
                    }
                    if let title = asr.fallbackNotificationTitle,
                       let body = asr.fallbackNotificationBody,
                       ASRStatusStore.shared.shouldNotifyFallback(reason) {
                        Notifier.send(title: title, body: body)
                    }
                } else {
                    showFeedback(notice, tone: .warning)
                }
            }

            // Local privacy command interception after ASR too!
            let cmd = DiaryCommandRouter.classify(transcript, hasActiveDraft: activeDraft != nil)
            switch cmd {
            case .discardDraft:
                discardActiveDraft(reason: "已按语音指令丢弃草稿，未保存")
                return
            case .deleteLastConfirmed:
                deleteMostRecentEntry()
                return
            case .none:
                break
            }

            processingLabel = AIModeStore.current == .saver
                ? "正在本地生成确认卡…"
                : (activeDraft == nil ? "正在理解与纠错…" : "正在按语音改稿…")
            await processUnderstandingBody(rawText: transcript, source: .voice, asrWarning: asr.fallbackNotice)
        } catch {
            // Keep audio in local retry draft area; never discard silently or fake success
            let keptURL: URL
            if isRetry {
                keptURL = fileURL
            } else {
                keptURL = DiaryRecorder.persistForRetry(fileURL)
            }
            pendingAudio = DiaryPendingAudio(
                fileURL: keptURL,
                durationSec: durationSec,
                errorMessage: error.localizedDescription,
                isRetrying: false,
                attachesToActiveDraft: activeDraft != nil
            )
            if let err = error as? DiaryAIError,
               case .asrFallbackFailed(let reason, _) = err,
               ASRStatusStore.shared.shouldNotifyFallback(reason) {
                Notifier.send(title: reason.notificationTitle, body: err.localizedDescription)
            }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            showFeedback(error.localizedDescription, tone: .warning)
        }
    }

    private func processUnderstanding(rawText: String, source: DiaryEntrySource) async {
        isProcessing = true
        processingLabel = AIModeStore.current == .saver
            ? "正在本地生成确认卡…"
            : (activeDraft == nil ? "正在理解与整理…" : "正在按指令改稿…")
        defer {
            isProcessing = false
            processingLabel = ""
        }
        await processUnderstandingBody(rawText: rawText, source: source)
    }

    private func processUnderstandingBody(rawText: String, source: DiaryEntrySource, asrWarning: String? = nil) async {
        let expenseCats = LedgerStore.shared.categories(for: .expense)
        let incomeCats = LedgerStore.shared.categories(for: .income)
        let existing = activeDraft

        do {
            let ai = try await DiaryAI.understand(
                rawText: rawText,
                source: source,
                existingDraft: existing,
                expenseCategories: expenseCats,
                incomeCategories: incomeCats
            )

            if let existing {
                var updated = DiaryDraftGuard.applyRevision(
                    existing: existing,
                    instructionRaw: rawText,
                    ai: ai
                )
                if let asrWarning, !asrWarning.isEmpty {
                    updated.warningMessage = asrWarning
                }
                activeDraft = updated
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                // ASR fallback warning is already shown once on the turn (and persistently inside the card).
                showFeedback(updated.summary, tone: .info)
            } else {
                let cleanedBody = ai.diaryText.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalBody = cleanedBody.isEmpty ? rawText : cleanedBody
                let bills = DiaryDraftGuard.filterBillCandidates(ai.billCandidates, diaryText: finalBody)
                let summary = ai.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "我理解的是下面这段内容，确认后再保存"
                    : ai.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let attachedPhotos = drainComposerPhotos()
                activeDraft = DiaryDraft(
                    dayKey: todayDayKey,
                    createdAt: Date(),
                    source: source,
                    rawText: rawText,
                    diaryText: finalBody,
                    diaryTextManuallyEdited: false,
                    summary: summary,
                    uncertain: DiaryDraftGuard.cleanTags(ai.uncertain),
                    mood: DiaryDraftGuard.cleanTags(ai.mood),
                    topics: DiaryDraftGuard.cleanTags(ai.topics),
                    people: DiaryDraftGuard.cleanTags(ai.people),
                    billCandidates: bills,
                    photos: attachedPhotos,
                    revisionCount: 0,
                    isLocalFallback: false,
                    warningMessage: asrWarning
                )
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        } catch {
            // AI chat failed (offline / missing Key / bad JSON): keep text draft intact and clearly warn
            let warn = "AI 理解暂时不可用（\(error.localizedDescription)），已保留原文，可手动修改或重试。"
            let combinedWarn = [asrWarning, warn].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            if var existing {
                existing.warningMessage = combinedWarn
                existing.isLocalFallback = true
                if !existing.diaryTextManuallyEdited {
                    existing.diaryText = existing.diaryText + "\n" + rawText
                }
                existing.summary = "AI 暂未连接，已保留这次补充（可手动改稿后保存）"
                activeDraft = existing
            } else {
                let attachedPhotos = drainComposerPhotos()
                activeDraft = DiaryDraft(
                    dayKey: todayDayKey,
                    createdAt: Date(),
                    source: source,
                    rawText: rawText,
                    diaryText: rawText,
                    diaryTextManuallyEdited: false,
                    summary: "已保留原始文字，确认后再保存",
                    uncertain: [],
                    mood: [],
                    topics: [],
                    people: [],
                    billCandidates: [],
                    photos: attachedPhotos,
                    revisionCount: 0,
                    isLocalFallback: true,
                    warningMessage: combinedWarn
                )
            }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            // Confirmation card displays `combinedWarn`; avoid repeating the ASR fallback notice in the toast.
            showFeedback(warn, tone: .warning)
        }
    }

    // MARK: - Home Quick Bookkeeping (Confirm card only, NEVER direct insert)

    func submitHomeQuickText(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !homeIsProcessing else { return }
        homeIsProcessing = true
        homeErrorMessage = nil
        Task {
            let (parsed, aiWarning) = await AIParser.parseChatDetailed(text: trimmed, history: [])
            await MainActor.run {
                homeIsProcessing = false
                LedgerStore.shared.lastOCRText = trimmed
                homePendingBillASRFallbackNotice = nil
                homePendingBillWarning = aiWarning
                homePendingBill = parsed
                if let aiWarning {
                    homeErrorMessage = "\(aiWarning)（已回退本地规则解析）"
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
    }

    func processHomeQuickAudio(_ clip: DiaryRecordedClip) {
        homeIsProcessing = true
        homeErrorMessage = nil
        Task {
            await runHomeQuickASR(fileURL: clip.fileURL, durationSec: clip.durationSec, isRetry: false)
        }
    }

    func retryHomePendingAudio() {
        guard var pending = homePendingAudio, !pending.isRetrying, !homeIsProcessing else { return }
        pending.isRetrying = true
        homePendingAudio = pending
        let fileURL = pending.fileURL
        let durationSec = pending.durationSec
        homeIsProcessing = true
        homeErrorMessage = nil
        Task {
            await runHomeQuickASR(fileURL: fileURL, durationSec: durationSec, isRetry: true)
        }
    }

    func discardHomePendingAudio() {
        if let pending = homePendingAudio {
            DiaryRecorder.deleteFile(pending.fileURL)
            homePendingAudio = nil
        }
        homeErrorMessage = nil
    }

    private func runHomeQuickASR(fileURL: URL, durationSec: TimeInterval, isRetry: Bool) async {
        do {
            let asr = try await DiaryAI.transcribe(fileURL: fileURL)
            DiaryRecorder.deleteFile(fileURL)
            if isRetry || homePendingAudio?.fileURL == fileURL {
                homePendingAudio = nil
            }
            if let reason = asr.fallbackReason,
               let title = asr.fallbackNotificationTitle,
               let body = asr.fallbackNotificationBody,
               ASRStatusStore.shared.shouldNotifyFallback(reason) {
                Notifier.send(title: title, body: body)
            }
            let text = asr.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let (parsed, aiWarning) = await AIParser.parseChatDetailed(text: text, history: [])
            homeIsProcessing = false
            LedgerStore.shared.lastOCRText = text
            homePendingBillASRFallbackNotice = asr.fallbackNotice
            homePendingBillWarning = aiWarning
            homePendingBill = parsed
            var bannerParts: [String] = []
            if let notice = asr.fallbackNotice, !notice.isEmpty {
                bannerParts.append(notice)
            }
            if let aiWarning, !aiWarning.isEmpty {
                bannerParts.append("\(aiWarning)（已回退本地规则解析）")
            }
            homeErrorMessage = bannerParts.isEmpty ? nil : bannerParts.joined(separator: "\n")
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } catch {
            let keptURL = isRetry ? fileURL : DiaryRecorder.persistForRetry(fileURL)
            homePendingAudio = DiaryPendingAudio(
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
            homeErrorMessage = error.localizedDescription
            homeIsProcessing = false
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }

    // MARK: - Draft Editing (protects manual edits from later voice revisions)

    func updateDraftText(_ newText: String) {
        guard var draft = activeDraft else { return }
        guard draft.diaryText != newText else { return }
        draft.diaryText = newText
        draft.diaryTextManuallyEdited = true
        activeDraft = draft
    }

    func unlockDraftTextForAI() {
        guard var draft = activeDraft else { return }
        draft.diaryTextManuallyEdited = false
        activeDraft = draft
        showFeedback("已解除正文锁定，下次语音改稿可调整正文", tone: .info)
    }

    func toggleDraftBill(id: UUID) {
        guard var draft = activeDraft,
              let idx = draft.billCandidates.firstIndex(where: { $0.id == id }) else { return }
        draft.billCandidates[idx].isSelected.toggle()
        draft.billCandidates[idx].manuallyEdited = true
        activeDraft = draft
    }

    func updateDraftBill(
        id: UUID,
        type: TxType,
        amountCents: Int,
        category: String,
        merchant: String,
        note: String
    ) {
        guard var draft = activeDraft,
              let idx = draft.billCandidates.firstIndex(where: { $0.id == id }) else { return }
        draft.billCandidates[idx].type = type
        draft.billCandidates[idx].amountCents = max(1, amountCents)
        draft.billCandidates[idx].category = category
        draft.billCandidates[idx].merchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.billCandidates[idx].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.billCandidates[idx].manuallyEdited = true
        activeDraft = draft
    }

    func removeDraftBill(id: UUID) {
        guard var draft = activeDraft else { return }
        draft.billCandidates.removeAll { $0.id == id }
        activeDraft = draft
    }
}
