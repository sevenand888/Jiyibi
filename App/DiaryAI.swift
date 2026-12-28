import Foundation
import AVFoundation
import Combine
import Speech

// MARK: - Voice Transcription (Saver: Apple On-Device Speech | Balanced/AI: Qwen default + DeepSeek fallback)
// MARK: - Diary Understanding (Saver: Local Card | Balanced/AI: Active Provider Chat)

/// Tracks whether Qwen ASR is currently healthy ("默认千问") or falling back to DeepSeek ("兜底中 DeepSeek").
/// Persisted in UserDefaults so Settings keeps reflecting fallback state until Qwen succeeds again.
final class ASRStatusStore: ObservableObject {
    static let shared = ASRStatusStore()
    static let fallbackReasonDefaultsKey = "asrQwenFallbackReason_v061"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var lastNotifiedFallbackReason: ASRFallbackReason?
    private var lastToastFallbackReason: ASRFallbackReason?

    @Published private(set) var activeFallbackReason: ASRFallbackReason?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let raw = defaults.string(forKey: Self.fallbackReasonDefaultsKey) ?? ""
        self.activeFallbackReason = ASRFallbackReason(rawValue: raw)
    }

    var persistedFallbackReason: ASRFallbackReason? {
        lock.lock()
        defer { lock.unlock() }
        let raw = defaults.string(forKey: Self.fallbackReasonDefaultsKey) ?? ""
        return ASRFallbackReason(rawValue: raw)
    }

    func markFallback(_ reason: ASRFallbackReason) {
        lock.lock()
        defaults.set(reason.rawValue, forKey: Self.fallbackReasonDefaultsKey)
        lock.unlock()
        if Thread.isMainThread {
            activeFallbackReason = reason
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.activeFallbackReason = reason
            }
        }
    }

    func clearFallback() {
        lock.lock()
        defaults.removeObject(forKey: Self.fallbackReasonDefaultsKey)
        lastNotifiedFallbackReason = nil
        lastToastFallbackReason = nil
        lock.unlock()
        if Thread.isMainThread {
            activeFallbackReason = nil
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.activeFallbackReason = nil
            }
        }
    }

    /// UI deduplication: notifies once per distinct fallback reason until Qwen recovers.
    func shouldNotifyFallback(_ reason: ASRFallbackReason) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard lastNotifiedFallbackReason != reason else { return false }
        lastNotifiedFallbackReason = reason
        return true
    }

    /// UI deduplication: shows the in-app orange fallback toast once per distinct fallback reason until Qwen recovers.
    func shouldShowFallbackToast(_ reason: ASRFallbackReason) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard lastToastFallbackReason != reason else { return false }
        lastToastFallbackReason = reason
        return true
    }
}

struct DiaryASRResult: Sendable {
    var requestId: String
    var text: String
    var durationMs: Int
    var provider: AIProvider = .qwen
    var fallbackReason: ASRFallbackReason? = nil
    var fallbackNotice: String? = nil
    var fallbackNotificationTitle: String? = nil
    var fallbackNotificationBody: String? = nil
}

enum DiaryAIError: LocalizedError {
    case missingAPIKey(String)
    case missingASRKey(providerName: String, followedFromChat: Bool)
    case missingASRBaseURL(String)
    case unsupportedFollowASRForCustom
    case missingModel(String)
    case invalidEndpoint(String)
    case audioTooLarge
    case audioBase64TooLarge(String)
    case audioReadFailed
    case emptyTranscript(String)
    case noOrganizableText
    case saverModeBlocked(String)
    case appleSpeechUnavailable(String)
    case asrFailed(String, Int, String)
    case asrFallbackFailed(ASRFallbackReason, String)
    case httpError(String, Int, String)
    case parseFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .saverModeBlocked(let feature):
            return "当前为「省钱」模式，「\(feature)」需要调用 AI，已跳过。可去「设置 → AI 模式」切换。"
        case .appleSpeechUnavailable(let detail):
            return "本机离线语音转写不可用：\(detail)（录音已保留，可重试或改用文字）。"
        case .missingAPIKey(let providerName):
            return "还没配置 \(providerName) API Key，请先去「设置 → AI 服务商与语音转写」填入并保存到钥匙串"
        case .missingASRKey(let providerName, let followedFromChat):
            let modeDesc = followedFromChat ? "跟随「\(providerName)」" : "已指定「\(providerName)」"
            return "当前语音转写\(modeDesc)，但未检测到 \(providerName) API Key。请去「设置 → AI 服务商与语音转写 → \(providerName)」填写 Key，或切换语音转写服务商 / 改用打字（录音已保留）。"
        case .missingASRBaseURL(let providerName):
            return "\(providerName)转写还没填写接口地址，请先去「设置 → AI 设置」配置（录音已保留）。"
        case .unsupportedFollowASRForCustom:
            return "当前 AI 服务商为「自定义」，「跟随 AI 服务商」无法确定转写接口。请去「设置 → AI 服务商与语音转写」单独勾选 DeepSeek 或通义千问，或改用打字 / 苹果键盘听写（录音已保留）。"
        case .missingModel(let providerName):
            return "\(providerName) 还没填写模型名，请先去「设置 → AI 服务商与语音转写」配置"
        case .invalidEndpoint(let providerName):
            return "\(providerName) 接口地址格式不对，请检查「设置 → AI 服务商与语音转写」"
        case .audioTooLarge:
            return "录音文件超过 8 MiB，无法上传转写"
        case .audioBase64TooLarge(let providerName):
            return "录音 Base64 编码超过 \(providerName) 单次 10 MiB 上限，请缩短到 120 秒以内再试（录音已保留）。"
        case .audioReadFailed:
            return "无法读取临时录音文件，请重新录制"
        case .emptyTranscript(let providerName):
            return "\(providerName) 没听清有效内容，请再说一遍、切换转写服务商或改用打字"
        case .noOrganizableText:
            return "当天没有可整理的文字碎片"
        case .asrFailed(let providerName, let code, let msg):
            let retryHint = "可点击重试或改用打字（录音已保留）。"
            if code > 0 {
                return msg.isEmpty
                    ? "\(providerName) 语音转写暂时失败（HTTP \(code)）。\(retryHint)"
                    : "\(providerName) 语音转写暂时失败（HTTP \(code)）：\(msg)。\(retryHint)"
            }
            return msg.isEmpty
                ? "\(providerName) 语音转写暂时失败。\(retryHint)"
                : "\(providerName) 语音转写暂时失败：\(msg)。\(retryHint)"
        case .asrFallbackFailed(let reason, let fallbackDetail):
            let cleaned = fallbackDetail.trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = cleaned.isEmpty ? "DeepSeek 兜底也失败" : "DeepSeek 兜底也失败：\(cleaned)"
            switch reason {
            case .missingKey:
                return "未填千问 Key，\(tail)。请去「设置 → AI 服务商与语音转写」填写千问 Key（录音已保留）。"
            case .quotaExhausted:
                return "千问额度没了，\(tail)。请充值千问或检查 DeepSeek Key/网络（录音已保留）。"
            case .invalidKey:
                return "千问 Key 失效，\(tail)。请去「设置 → AI 服务商与语音转写」更新千问 Key（录音已保留）。"
            }
        case .httpError(let providerName, let code, let msg):
            if code > 0 {
                return msg.isEmpty
                    ? "\(providerName)调用失败（HTTP \(code)）"
                    : "\(providerName)调用失败（HTTP \(code)）：\(msg)"
            }
            return msg.isEmpty
                ? "\(providerName)调用失败"
                : "\(providerName)调用失败：\(msg)"
        case .parseFailed(let providerName, let msg):
            return "\(providerName)返回格式异常：\(msg)"
        }
    }
}

typealias ASRHTTPHandler = AITransport.Handler

enum DiaryAI {
    private static let maxASRBytes = 8 * 1024 * 1024
    private static let maxQwenBase64DataURILength = 10 * 1024 * 1024

    // MARK: - Qwen Error Classification (Fallback ONLY on quota/balance/key issues)

    /// Returns a fallback reason ONLY when Qwen (DashScope/Bailian) is explicitly unavailable due to
    /// quota/balance exhaustion or invalid/revoked key. Timeouts, network failures, 5xx, generic 429
    /// rate-limits (`Throttling.RateQuota`), and bad-audio 4xx return nil so callers prompt the user
    /// to retry instead of falsely claiming quota ran out.
    static func classifyQwenASRFallback(status: Int, responseData: Data) -> ASRFallbackReason? {
        if status == 402 {
            return .quotaExhausted
        }

        let (codeText, typeText, msgText) = extractStructuredErrorFields(from: responseData)
        let combined = [codeText, typeText, msgText]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()

        let quotaKeywords = [
            "insufficient_balance", "insufficient balance",
            "insufficient_quota", "insufficient quota",
            "quota_exceeded", "quota exceeded",
            "exceeded your current quota", "out of credit", "no credit",
            "billing_hard_limit", "billing_not_active", "payment required",
            "arrearage", "overdue", "account_suspended",
            "allocationquota", "freetieronly", "free_tier_exhausted", "free tier exhausted",
            "accessdenied.unpurchased", "in_debt", "account in debt",
            "余额不足", "余额为零", "额度不足", "额度已用完", "额度用完", "额度没了", "额度耗尽",
            "免费额度已用完", "免费额度用完", "已耗尽", "欠费停服", "欠费", "请充值", "账户余额",
        ]
        if quotaKeywords.contains(where: { combined.contains($0) }) {
            return .quotaExhausted
        }

        if status == 401 || status == 403 {
            return .invalidKey
        }

        let invalidKeyKeywords = [
            "invalid_api_key", "invalid api key", "invalidapikey", "incorrect api key",
            "authentication fails", "authentication failed", "authentication_error",
            "api key expired", "api_key_expired",
            "api key invalid", "key is invalid", "key has been revoked", "key revoked",
            "unauthorized",
            "密钥无效", "密钥失效", "key无效", "key失效", "鉴权失败", "认证失败",
        ]
        if invalidKeyKeywords.contains(where: { combined.contains($0) }) {
            return .invalidKey
        }

        return nil
    }

    private static func extractStructuredErrorFields(from data: Data) -> (code: String, type: String, message: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(data: data.prefix(400), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ("", "", raw)
        }
        var code = ""
        var type = ""
        var message = ""
        if let errObj = obj["error"] as? [String: Any] {
            if let v = errObj["code"] { code = String(describing: v) }
            if let v = errObj["type"] { type = String(describing: v) }
            if let v = errObj["message"] as? String { message = v }
        } else if let errStr = obj["error"] as? String {
            message = errStr
        }
        if code.isEmpty, let v = obj["code"] { code = String(describing: v) }
        if type.isEmpty, let v = obj["type"] { type = String(describing: v) }
        if message.isEmpty, let v = obj["message"] as? String { message = v }
        return (code, type, message)
    }

    // MARK: - ASR Dispatch (Saver -> Apple On-Device Speech; Balanced/AI -> Qwen default + DeepSeek fallback)

    static func transcribe(fileURL: URL) async throws -> DiaryASRResult {
        try await transcribe(
            fileURL: fileURL,
            mode: AIModeStore.current,
            asrChoice: AIParser.asrProvider,
            chatProvider: AIParser.currentProvider,
            statusStore: .shared,
            apiKeyLookup: { $0 == .custom ? AIParser.customASRAPIKey() : AIParser.apiKey(for: $0) },
            customASRBaseURL: AIParser.customASRBaseURL(),
            customASRModel: AIParser.customASRModel(),
            customASRProtocol: AIParser.customASRProtocol(),
            timeout: AIParser.timeoutInterval,
            httpHandler: AITransport.live
        )
    }

    static func transcribe(
        fileURL: URL,
        mode: AIMode,
        asrChoice: ASRProvider,
        chatProvider: AIProvider,
        statusStore: ASRStatusStore = .shared,
        apiKeyLookup: (AIProvider) -> String,
        customASRBaseURL: String? = nil,
        customASRModel: String? = nil,
        customASRProtocol: CustomASRProtocol = .multipart,
        timeout: TimeInterval = AIParser.timeoutInterval,
        httpHandler: ASRHTTPHandler
    ) async throws -> DiaryASRResult {
        if mode == .saver {
            return try await transcribeWithAppleSpeechOnDevice(fileURL: fileURL)
        }
        let resolvedCustomURL = customASRBaseURL ?? AIParser.customASRBaseURL()
        let resolvedCustomModel = customASRModel ?? AIParser.customASRModel()
        let customConfigured = AIParser.isCustomASRConfigured(
            baseURL: resolvedCustomURL,
            model: resolvedCustomModel,
            apiKey: apiKeyLookup(.custom),
            protocolKind: customASRProtocol
        )
        guard let target = AIParser.effectiveASRProvider(
            asrChoice: asrChoice,
            chatProvider: chatProvider,
            isCustomASRConfigured: customConfigured
        ) else {
            throw DiaryAIError.unsupportedFollowASRForCustom
        }
        let followedFromChat = (asrChoice == .followAI)
        switch target {
        case .qwen:
            return try await transcribeWithQwenAndFallback(
                fileURL: fileURL,
                statusStore: statusStore,
                apiKeyLookup: apiKeyLookup,
                timeout: timeout,
                httpHandler: httpHandler
            )
        case .deepseek:
            return try await transcribeWithDeepSeek(
                fileURL: fileURL,
                followedFromChat: followedFromChat,
                apiKeyLookup: apiKeyLookup,
                timeout: timeout,
                httpHandler: httpHandler
            )
        case .custom:
            return try await transcribeWithCustom(
                fileURL: fileURL,
                followedFromChat: followedFromChat,
                baseURL: resolvedCustomURL,
                modelName: resolvedCustomModel,
                apiKey: apiKeyLookup(.custom),
                protocolKind: customASRProtocol,
                timeout: timeout,
                httpHandler: httpHandler
            )
        }
    }

    private static func transcribeWithQwenAndFallback(
        fileURL: URL,
        statusStore: ASRStatusStore,
        apiKeyLookup: (AIProvider) -> String,
        timeout: TimeInterval,
        httpHandler: ASRHTTPHandler
    ) async throws -> DiaryASRResult {
        let qwenKey = apiKeyLookup(.qwen).trimmingCharacters(in: .whitespacesAndNewlines)
        if qwenKey.isEmpty {
            return try await fallbackToDeepSeek(
                fileURL: fileURL,
                reason: .missingKey,
                statusStore: statusStore,
                apiKeyLookup: apiKeyLookup,
                timeout: timeout,
                httpHandler: httpHandler
            )
        }

        do {
            let result = try await transcribeWithQwen(
                fileURL: fileURL,
                apiKey: qwenKey,
                timeout: timeout,
                httpHandler: httpHandler
            )
            // Qwen recovered / succeeded — clear fallback status.
            statusStore.clearFallback()
            return result
        } catch let fallbackTrigger as QwenFallbackTrigger {
            return try await fallbackToDeepSeek(
                fileURL: fileURL,
                reason: fallbackTrigger.reason,
                statusStore: statusStore,
                apiKeyLookup: apiKeyLookup,
                timeout: timeout,
                httpHandler: httpHandler
            )
        }
    }

    private struct QwenFallbackTrigger: Error {
        let reason: ASRFallbackReason
    }

    private static func fallbackToDeepSeek(
        fileURL: URL,
        reason: ASRFallbackReason,
        statusStore: ASRStatusStore,
        apiKeyLookup: (AIProvider) -> String,
        timeout: TimeInterval,
        httpHandler: ASRHTTPHandler
    ) async throws -> DiaryASRResult {
        let dsKey = apiKeyLookup(.deepseek).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dsKey.isEmpty else {
            throw DiaryAIError.asrFallbackFailed(reason, "未填 DeepSeek API Key")
        }
        do {
            var dsResult = try await transcribeWithDeepSeek(
                fileURL: fileURL,
                followedFromChat: false,
                apiKeyLookup: apiKeyLookup,
                timeout: timeout,
                httpHandler: httpHandler
            )
            statusStore.markFallback(reason)
            dsResult.provider = .deepseek
            dsResult.fallbackReason = reason
            dsResult.fallbackNotice = reason.bannerText
            dsResult.fallbackNotificationTitle = reason.notificationTitle
            dsResult.fallbackNotificationBody = reason.notificationBody
            return dsResult
        } catch {
            let detail = error.localizedDescription
            throw DiaryAIError.asrFallbackFailed(reason, detail)
        }
    }

    // MARK: - Apple On-Device Speech (Saver Mode: audio never leaves the device)

    private static func transcribeWithAppleSpeechOnDevice(fileURL: URL) async throws -> DiaryASRResult {
        let authStatus = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            let current = SFSpeechRecognizer.authorizationStatus()
            if current == .notDetermined {
                SFSpeechRecognizer.requestAuthorization { status in
                    cont.resume(returning: status)
                }
            } else {
                cont.resume(returning: current)
            }
        }
        guard authStatus == .authorized else {
            throw DiaryAIError.appleSpeechUnavailable("未获得语音识别权限，请在系统「设置 → 记一笔 → 语音识别」中允许")
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer() else {
            throw DiaryAIError.appleSpeechUnavailable("当前系统语言不支持本地识别")
        }
        guard recognizer.isAvailable else {
            throw DiaryAIError.appleSpeechUnavailable("系统语音识别暂不可用")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw DiaryAIError.appleSpeechUnavailable("当前设备尚未就绪中文离线语音模型，请连接 Wi-Fi 在系统听写设置中下载，或切换常规模式")
        }

        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false

        let text: String = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    guard once.tryFire() else { return }
                    cont.resume(throwing: DiaryAIError.appleSpeechUnavailable(error.localizedDescription))
                    return
                }
                if let result, result.isFinal {
                    guard once.tryFire() else { return }
                    cont.resume(returning: result.bestTranscription.formattedString)
                }
            }
            _ = task
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw DiaryAIError.emptyTranscript("苹果本地识别")
        }
        let byteSize = (try? Data(contentsOf: fileURL).count) ?? 44
        let durationMs = Int((Double(max(0, byteSize - 44)) / 32.0).rounded())
        return DiaryASRResult(requestId: "apple-ondevice", text: cleaned, durationMs: durationMs)
    }

    // MARK: - Silent WAV Generator & ASR Connectivity Test (No Mic / No Permission)

    static let asrTestResourceName = "asr_test"
    static let asrTestResourceExtension = "m4a"
    static let asrTestExpectedPhrase = "正在测试语音转文字的音频，作者微信hs888p"
    static let asrTestKeywords = ["测试", "语音转文字"]
    static let asrTestNoTextMessage = "接口通但没转出文字，可能协议选错"
    static let asrTestSuspiciousReplyMessage = "疑似聊天回复，可能协议选错或商家不支持音频"
    static let asrTestMaxLengthRatio = 2.0
    static let asrTestRefusalPhrases = [
        "无法", "不能处理", "不支持音频", "无法识别音频",
        "没有看到", "没看到", "看不到", "未看到",
        "没有收到", "没收到", "未收到",
        "听不到", "听不见", "没有听到", "没听到", "未听到",
        "没有音频", "没音频", "未提供音频", "未检测到音频",
        "没有上传", "没上传", "未上传",
        "请上传", "请提供", "请发送",
        "抱歉", "不好意思",
        "no audio", "cannot hear", "can't hear", "unable to",
    ]

    static func asrTestComparisonLines(transcript: String) -> (expected: String, actual: String) {
        let displayActual = transcript.isEmpty ? "（空文本）" : transcript
        return (
            expected: "正确答案：\(asrTestExpectedPhrase)",
            actual: "转写结果：\(displayActual)"
        )
    }

    private static let asrTestWAVCacheLock = NSLock()
    private static var cachedBundledASRTestWAV: Data?

    /// Wraps raw 16-bit mono signed little-endian PCM bytes in a 44-byte RIFF/WAVE header.
    private static func wrapPCM16InWAV(pcmData: Data, sampleRate: Int = 16000) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = UInt32(sampleRate) * UInt32(blockAlign)
        let dataSize = UInt32(pcmData.count)
        let riffChunkSize = UInt32(36) + dataSize

        var data = Data()
        data.reserveCapacity(44 + pcmData.count)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(riffChunkSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE(UInt32(16))           // PCM subchunk1 size
        appendLE(UInt16(1))            // AudioFormat = PCM
        appendLE(channels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        data.append(pcmData)
        return data
    }

    /// Generates a valid 16kHz mono 16-bit PCM RIFF/WAVE clip filled with silence.
    static func makeSilentWAVData(durationSeconds: Double = 1.0, sampleRate: Int = 16000) -> Data {
        let clampedDuration = max(0.2, min(durationSeconds, 5.0))
        let sampleCount = max(1, Int((Double(sampleRate) * clampedDuration).rounded()))
        let pcmData = Data(count: sampleCount * 2)
        return wrapPCM16InWAV(pcmData: pcmData, sampleRate: sampleRate)
    }

    enum ASRTestAudioError: LocalizedError {
        case resourceMissing
        case converterUnavailable
        case conversionFailed(String)

        var errorDescription: String? {
            switch self {
            case .resourceMissing:
                return "未找到内置测试音频（\(DiaryAI.asrTestResourceName).\(DiaryAI.asrTestResourceExtension)）"
            case .converterUnavailable:
                return "音频解码器初始化失败"
            case .conversionFailed(let detail):
                return "测试音频解码失败：\(detail)"
            }
        }
    }

    /// Loads the bundled Chinese speech test clip (`asr_test.m4a`) and decodes it to
    /// 16kHz mono 16-bit PCM WAV so every ASR protocol receives real spoken audio in the
    /// same wire format produced by `DiaryRecorder`.
    static func loadBundledASRTestWAVData(bundle: Bundle = .main) throws -> Data {
        let useMainCache = bundle == .main
        if useMainCache {
            asrTestWAVCacheLock.lock()
            let cached = cachedBundledASRTestWAV
            asrTestWAVCacheLock.unlock()
            if let cached { return cached }
        }
        guard let url = bundle.url(forResource: asrTestResourceName, withExtension: asrTestResourceExtension) else {
            throw ASRTestAudioError.resourceMissing
        }
        let audioFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let inputFormat = audioFile.processingFormat
        let chunkFrames: AVAudioFrameCount = 4096
        let totalFrames = audioFile.length

        var pcmData = Data()
        pcmData.reserveCapacity(max(0, Int(totalFrames)) * 2)

        if Int(inputFormat.sampleRate.rounded()) == 16000 && inputFormat.channelCount == 1 {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames) else {
                throw ASRTestAudioError.converterUnavailable
            }
            while audioFile.framePosition < totalFrames {
                let remaining = totalFrames - audioFile.framePosition
                let toRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                guard toRead > 0 else { break }
                buffer.frameLength = 0
                do {
                    try audioFile.read(into: buffer, frameCount: toRead)
                } catch {
                    if !pcmData.isEmpty { break }
                    throw ASRTestAudioError.conversionFailed(error.localizedDescription)
                }
                guard buffer.frameLength > 0, let channelData = buffer.int16ChannelData else { break }
                pcmData.append(UnsafeBufferPointer(start: channelData[0], count: Int(buffer.frameLength)))
            }
        } else {
            guard let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16000,
                channels: 1,
                interleaved: true
            ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw ASRTestAudioError.converterUnavailable
            }
            let ratio = outputFormat.sampleRate / max(1, inputFormat.sampleRate)
            let outputChunkFrames = max(AVAudioFrameCount(1024), AVAudioFrameCount((Double(chunkFrames) * ratio).rounded(.up)) + 512)
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames),
                  let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputChunkFrames) else {
                throw ASRTestAudioError.converterUnavailable
            }

            var reachedEOF = false
            var conversionError: NSError?
            while true {
                outputBuffer.frameLength = 0
                let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                    if reachedEOF || audioFile.framePosition >= totalFrames {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    let remaining = totalFrames - audioFile.framePosition
                    let toRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                    guard toRead > 0 else {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    inputBuffer.frameLength = 0
                    do {
                        try audioFile.read(into: inputBuffer, frameCount: toRead)
                    } catch {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    if inputBuffer.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inputBuffer
                }
                if status == .haveData || status == .endOfStream {
                    if outputBuffer.frameLength > 0, let channelData = outputBuffer.int16ChannelData {
                        pcmData.append(UnsafeBufferPointer(start: channelData[0], count: Int(outputBuffer.frameLength)))
                    }
                    if status == .endOfStream { break }
                } else {
                    break
                }
            }
            if pcmData.isEmpty, let err = conversionError {
                throw ASRTestAudioError.conversionFailed(err.localizedDescription)
            }
        }

        guard !pcmData.isEmpty else {
            throw ASRTestAudioError.conversionFailed("解码结果为空")
        }

        let wav = wrapPCM16InWAV(pcmData: pcmData, sampleRate: 16000)
        if useMainCache {
            asrTestWAVCacheLock.lock()
            cachedBundledASRTestWAV = wav
            asrTestWAVCacheLock.unlock()
        }
        return wav
    }

    /// Evaluates a transcription result against expected test phrase rules:
    /// rejects empty replies, refusal/chatty replies, replies much longer than the reference phrase,
    /// and text missing all expected keywords (`测试` / `语音转文字`).
    static func evaluateASRTestTranscript(_ rawText: String, modelLabel: String, elapsedMs: Int) -> AITestResult {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return AITestResult(
                success: false,
                message: "\(asrTestNoTextMessage)（\(modelLabel)，\(elapsedMs) ms）",
                transcript: "",
                elapsedMs: elapsedMs
            )
        }
        let lower = text.lowercased()
        if let refused = asrTestRefusalPhrases.first(where: { lower.contains($0.lowercased()) }) {
            return AITestResult(
                success: false,
                message: "\(asrTestSuspiciousReplyMessage)（\(modelLabel)，\(elapsedMs) ms；含「\(refused)」）",
                transcript: text,
                elapsedMs: elapsedMs
            )
        }
        let maxExpectedLength = Int((Double(asrTestExpectedPhrase.count) * asrTestMaxLengthRatio).rounded(.up))
        if text.count > maxExpectedLength {
            return AITestResult(
                success: false,
                message: "\(asrTestSuspiciousReplyMessage)（\(modelLabel)，\(elapsedMs) ms；回复过长，\(text.count) 字）",
                transcript: text,
                elapsedMs: elapsedMs
            )
        }
        let matched = asrTestKeywords.contains(where: { text.contains($0) })
        if matched {
            return AITestResult(
                success: true,
                message: "转写成功（\(modelLabel)，\(elapsedMs) ms）",
                transcript: text,
                elapsedMs: elapsedMs
            )
        }
        return AITestResult(
            success: false,
            message: "\(asrTestNoTextMessage)（\(modelLabel)，\(elapsedMs) ms；未命中预期关键词）",
            transcript: text,
            elapsedMs: elapsedMs
        )
    }

    private struct DeepSeekASRResponse: Decodable {
        var request_id: String?
        var text: String?
        var duration_ms: Int?
    }

    private struct QwenASRResponse: Decodable {
        struct ContentPart: Decodable {
            var type: String?
            var text: String?
        }
        struct Msg: Decodable {
            var content: String?

            enum CodingKeys: String, CodingKey {
                case content
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                if let s = try? c.decode(String.self, forKey: .content) {
                    content = s
                } else if let parts = try? c.decode([ContentPart].self, forKey: .content) {
                    content = parts.compactMap(\.text).joined()
                } else {
                    content = nil
                }
            }
        }
        struct Choice: Decodable {
            var message: Msg
        }
        struct AudioInfo: Decodable {
            var seconds: Double?
        }
        var id: String?
        var choices: [Choice]?
        var audio_info: AudioInfo?
    }

    private enum OpenAIASRDecodeResult {
        case text(String)
        case missingText
        case invalidJSON
    }

    private static func decodeCustomASRResponse(from data: Data, protocolKind: CustomASRProtocol) -> (result: OpenAIASRDecodeResult, durationMs: Int?) {
        if protocolKind != .multipart {
            guard let decoded = try? JSONDecoder().decode(QwenASRResponse.self, from: data) else {
                return (.invalidJSON, nil)
            }
            guard let text = decoded.choices?.first?.message.content else {
                return (.missingText, nil)
            }
            return (.text(text), nil)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (.invalidJSON, nil)
        }
        var durationMs: Int? = nil
        if let dur = obj["duration"] as? Double, dur.isFinite, dur > 0 {
            durationMs = Int((dur * 1000.0).rounded())
        } else if let durNum = obj["duration"] as? NSNumber {
            let value = durNum.doubleValue
            if value.isFinite, value > 0 {
                durationMs = Int((value * 1000.0).rounded())
            }
        }
        guard let text = obj["text"] as? String else {
            return (.missingText, durationMs)
        }
        return (.text(text), durationMs)
    }

    /// Sends the bundled Chinese speech test clip (decoded to 16kHz mono PCM WAV) to the specified
    /// ASR provider without touching the microphone and without falling back to another provider.
    /// Success requires the returned transcript to contain one of `asrTestKeywords` (`测试` / `语音转文字`).
    static func testASRConnection(
        provider: AIProvider,
        baseURLOverride: String? = nil,
        modelOverride: String? = nil,
        apiKeyOverride: String? = nil,
        customASRProtocol: CustomASRProtocol = .multipart,
        timeout: TimeInterval = AIParser.timeoutInterval,
        testAudioDataOverride: Data? = nil,
        httpHandler: ASRHTTPHandler = AITransport.live
    ) async -> AITestResult {
        let key: String
        if let apiKeyOverride {
            key = apiKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if provider == .custom {
            key = AIParser.customASRAPIKey().trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            key = AIParser.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let audioData: Data
        if let testAudioDataOverride {
            audioData = testAudioDataOverride
        } else {
            do {
                audioData = try loadBundledASRTestWAVData()
            } catch {
                return AITestResult(success: false, message: "内置测试音频加载失败：\(error.localizedDescription)")
            }
        }
        let started = Date()

        switch provider {
        case .deepseek:
            guard !key.isEmpty else {
                return AITestResult(success: false, message: "请先填写并保存 \(provider.displayName) API Key")
            }
            let modelLabel = "DeepSeek ASR"
            guard let url = AIParser.resolveASRURL(baseURLOverride: baseURLOverride) else {
                return AITestResult(success: false, message: "转写测试失败（\(modelLabel)）：接口地址格式不对")
            }
            let req = makeDeepSeekASRRequest(url: url, apiKey: key, audioData: audioData, timeout: timeout)
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await httpHandler(req)
            } catch {
                return AITestResult(success: false, message: "转写测试失败（\(modelLabel)）：\(error.localizedDescription)")
            }
            let elapsedMs = max(1, Int((Date().timeIntervalSince(started) * 1000).rounded()))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let detail = AIParser.extractServerError(from: data)
                return AITestResult(
                    success: false,
                    message: detail.isEmpty
                        ? "转写测试失败（\(modelLabel)，HTTP \(status)）"
                        : "转写测试失败（\(modelLabel)，HTTP \(status)：\(detail)）"
                )
            }
            guard let decoded = try? JSONDecoder().decode(DeepSeekASRResponse.self, from: data) else {
                return AITestResult(success: false, message: "转写测试失败（\(modelLabel)）：HTTP 200 但返回格式异常")
            }
            return evaluateASRTestTranscript(decoded.text ?? "", modelLabel: modelLabel, elapsedMs: elapsedMs)

        case .qwen:
            guard !key.isEmpty else {
                return AITestResult(success: false, message: "请先填写并保存 \(provider.displayName) API Key")
            }
            let trimmedModel = (modelOverride ?? AIParser.effectiveQwenASRModel).trimmingCharacters(in: .whitespacesAndNewlines)
            let modelName = trimmedModel.isEmpty ? AIParser.defaultQwenASRModel : trimmedModel
            guard let url = AIParser.resolveQwenASRURL(baseURLOverride: baseURLOverride) else {
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：接口地址格式不对")
            }
            let req: URLRequest
            do {
                req = try makeQwenASRRequest(url: url, apiKey: key, modelName: modelName, audioData: audioData, timeout: timeout)
            } catch {
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：请求构造失败")
            }
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await httpHandler(req)
            } catch {
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：\(error.localizedDescription)")
            }
            let elapsedMs = max(1, Int((Date().timeIntervalSince(started) * 1000).rounded()))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let detail = AIParser.extractServerError(from: data)
                return AITestResult(
                    success: false,
                    message: detail.isEmpty
                        ? "转写测试失败（\(modelName)，HTTP \(status)）"
                        : "转写测试失败（\(modelName)，HTTP \(status)：\(detail)）"
                )
            }
            guard let decoded = try? JSONDecoder().decode(QwenASRResponse.self, from: data),
                  let first = decoded.choices?.first else {
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：HTTP 200 但返回格式异常")
            }
            return evaluateASRTestTranscript(first.message.content ?? "", modelLabel: modelName, elapsedMs: elapsedMs)

        case .custom:
            let rawBaseURL = (baseURLOverride ?? AIParser.customASRBaseURL()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawBaseURL.isEmpty else {
                return AITestResult(success: false, message: "转写测试失败（自定义）：请先填写接口地址")
            }
            guard let url = AIParser.resolveCustomASRURL(baseURLOverride: rawBaseURL, protocolKind: customASRProtocol) else {
                return AITestResult(success: false, message: "转写测试失败（自定义）：接口地址格式不对")
            }
            let modelName = (modelOverride ?? AIParser.customASRModel()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modelName.isEmpty else {
                return AITestResult(success: false, message: "转写测试失败（自定义）：请先填写转写模型名")
            }
            guard !key.isEmpty else {
                return AITestResult(success: false, message: "请先填写并保存 自定义转写 API Key")
            }
            let req: URLRequest
            do {
                req = try makeCustomASRRequest(url: url, apiKey: key, modelName: modelName, audioData: audioData, protocolKind: customASRProtocol, timeout: timeout)
            } catch {
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：请求构造失败")
            }
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await httpHandler(req)
            } catch {
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：\(error.localizedDescription)")
            }
            let elapsedMs = max(1, Int((Date().timeIntervalSince(started) * 1000).rounded()))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let detail = AIParser.extractServerError(from: data)
                return AITestResult(
                    success: false,
                    message: detail.isEmpty
                        ? "转写测试失败（\(modelName)，HTTP \(status)）"
                        : "转写测试失败（\(modelName)，HTTP \(status)：\(detail)）"
                )
            }
            let decoded = decodeCustomASRResponse(from: data, protocolKind: customASRProtocol)
            switch decoded.result {
            case .invalidJSON:
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：HTTP 200 但返回格式异常")
            case .missingText:
                let field = customASRProtocol == .multipart ? "text 字段" : "choices.message.content 转写文本"
                return AITestResult(success: false, message: "转写测试失败（\(modelName)）：HTTP 200 但响应缺少 \(field)")
            case .text(let rawText):
                return evaluateASRTestTranscript(rawText, modelLabel: modelName, elapsedMs: elapsedMs)
            }
        }
    }

    private static func makeCustomASRRequest(
        url: URL,
        apiKey: String,
        modelName: String,
        audioData: Data,
        protocolKind: CustomASRProtocol,
        timeout: TimeInterval
    ) throws -> URLRequest {
        if protocolKind == .chatCompletions {
            // OpenAI audio chat accepts raw Base64 and an explicit format.
            // https://developers.openai.com/api/docs/guides/audio-chat-completions
            let payload: [String: Any] = [
                "model": modelName,
                "stream": false,
                "messages": [[
                    "role": "user",
                    "content": [
                        ["type": "text", "text": "请准确转写音频中的原话，只返回转写正文。不要回答、总结或补充内容；无可识别语音时返回空字符串。"],
                        ["type": "input_audio", "input_audio": ["data": audioData.base64EncodedString(), "format": "wav"]],
                    ],
                ]],
            ]
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            return req
        }
        let boundary = "Boundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"model\"\r\n\r\n".utf8))
        body.append(Data("\(modelName)\r\n".utf8))
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        return req
    }

    private static func makeDeepSeekASRRequest(url: URL, apiKey: String, audioData: Data, timeout: TimeInterval) -> URLRequest {
        let boundary = "Boundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        return req
    }

    private static func makeQwenASRRequest(
        url: URL,
        apiKey: String,
        modelName: String,
        audioData: Data,
        timeout: TimeInterval
    ) throws -> URLRequest {
        let dataURI = "data:audio/wav;base64," + audioData.base64EncodedString()
        let audioPart: [String: Any] = [
            "type": "input_audio",
            "input_audio": [
                "data": dataURI,
            ],
        ]
        let userMessage: [String: Any] = [
            "role": "user",
            "content": [audioPart],
        ]
        let asrOptions: [String: Any] = [
            "enable_itn": true,
        ]
        let payload: [String: Any] = [
            "model": modelName,
            "stream": false,
            "messages": [userMessage],
            "asr_options": asrOptions,
        ]

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return req
    }

    // MARK: - DeepSeek ASR: POST {deepseekBaseURL}/v1/tools/asr (Strictly DeepSeek Key & BaseURL)

    private static func transcribeWithDeepSeek(
        fileURL: URL,
        followedFromChat: Bool,
        apiKeyLookup: (AIProvider) -> String,
        timeout: TimeInterval,
        httpHandler: ASRHTTPHandler
    ) async throws -> DiaryASRResult {
        let providerName = AIProvider.deepseek.displayName
        let key = apiKeyLookup(.deepseek).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw DiaryAIError.missingASRKey(providerName: providerName, followedFromChat: followedFromChat)
        }
        guard let url = AIParser.resolveASRURL() else {
            throw DiaryAIError.invalidEndpoint(providerName)
        }
        guard let audioData = try? Data(contentsOf: fileURL), !audioData.isEmpty else {
            throw DiaryAIError.audioReadFailed
        }
        guard audioData.count <= maxASRBytes else {
            throw DiaryAIError.audioTooLarge
        }

        let req = makeDeepSeekASRRequest(url: url, apiKey: key, audioData: audioData, timeout: timeout)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await httpHandler(req)
        } catch {
            throw DiaryAIError.asrFailed(providerName, 0, error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = AIParser.extractServerError(from: data)
            throw DiaryAIError.asrFailed(providerName, status, detail)
        }

        guard let decoded = try? JSONDecoder().decode(DeepSeekASRResponse.self, from: data) else {
            throw DiaryAIError.parseFailed(providerName, "转写响应无法解析")
        }
        let text = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DiaryAIError.emptyTranscript(providerName) }
        return DiaryASRResult(
            requestId: decoded.request_id ?? "",
            text: text,
            durationMs: decoded.duration_ms ?? 0,
            provider: .deepseek
        )
    }

    // MARK: - Custom OpenAI-compatible ASR: POST {baseURL}/audio/transcriptions (Strictly No Fallback)

    private static func transcribeWithCustom(
        fileURL: URL,
        followedFromChat: Bool,
        baseURL: String,
        modelName: String,
        apiKey: String,
        protocolKind: CustomASRProtocol,
        timeout: TimeInterval,
        httpHandler: ASRHTTPHandler
    ) async throws -> DiaryASRResult {
        let providerName = AIProvider.custom.displayName
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            throw DiaryAIError.missingASRBaseURL(providerName)
        }
        guard let url = AIParser.resolveCustomASRURL(baseURLOverride: trimmedURL, protocolKind: protocolKind) else {
            throw DiaryAIError.invalidEndpoint(providerName)
        }
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw DiaryAIError.missingModel(providerName)
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw DiaryAIError.missingASRKey(providerName: providerName, followedFromChat: followedFromChat)
        }
        guard let audioData = try? Data(contentsOf: fileURL), !audioData.isEmpty else {
            throw DiaryAIError.audioReadFailed
        }
        guard audioData.count <= maxASRBytes else {
            throw DiaryAIError.audioTooLarge
        }

        let req = try makeCustomASRRequest(
            url: url,
            apiKey: trimmedKey,
            modelName: trimmedModel,
            audioData: audioData,
            protocolKind: protocolKind,
            timeout: timeout
        )

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await httpHandler(req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            throw DiaryAIError.asrFailed(providerName, 0, error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = AIParser.extractServerError(from: data)
            throw DiaryAIError.asrFailed(providerName, status, detail)
        }

        let decoded = decodeCustomASRResponse(from: data, protocolKind: protocolKind)
        let rawText: String
        switch decoded.result {
        case .invalidJSON:
            throw DiaryAIError.parseFailed(providerName, "转写响应无法解析")
        case .missingText:
            let field = protocolKind == .multipart ? "text 字段" : "choices.message.content 转写文本"
            throw DiaryAIError.parseFailed(providerName, "转写响应缺少 \(field)")
        case .text(let value):
            rawText = value
        }

        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw DiaryAIError.emptyTranscript(providerName)
        }
        return DiaryASRResult(
            requestId: "",
            text: text,
            durationMs: decoded.durationMs ?? 0,
            provider: .custom
        )
    }

    // MARK: - Qwen ASR (Bailian OpenAI-compatible Chat Completions, Base64 Data URI WAV, no OSS/relay)
    // Docs: POST {qwenBaseURL}/chat/completions with model="qwen3-asr-flash", input_audio.data="data:audio/wav;base64,..."
    // Limits: short audio (<= 3 min official guidance; app caps at 120s), Base64 <= 10 MiB.

    private static func transcribeWithQwen(
        fileURL: URL,
        apiKey key: String,
        timeout: TimeInterval,
        httpHandler: ASRHTTPHandler
    ) async throws -> DiaryASRResult {
        let providerName = AIProvider.qwen.displayName
        guard let url = AIParser.resolveQwenASRURL() else {
            throw DiaryAIError.invalidEndpoint(providerName)
        }
        let modelName = AIParser.effectiveQwenASRModel
        guard !modelName.isEmpty else {
            throw DiaryAIError.missingModel(providerName)
        }
        guard let audioData = try? Data(contentsOf: fileURL), !audioData.isEmpty else {
            throw DiaryAIError.audioReadFailed
        }
        guard audioData.count <= maxASRBytes else {
            throw DiaryAIError.audioTooLarge
        }

        let dataURIPrefix = "data:audio/wav;base64,"
        let estimatedEncodedLen = ((audioData.count + 2) / 3) * 4 + dataURIPrefix.count
        guard estimatedEncodedLen <= maxQwenBase64DataURILength else {
            throw DiaryAIError.audioBase64TooLarge(providerName)
        }

        let req: URLRequest
        do {
            req = try makeQwenASRRequest(url: url, apiKey: key, modelName: modelName, audioData: audioData, timeout: timeout)
        } catch {
            throw DiaryAIError.asrFailed(providerName, 0, "请求构造失败")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await httpHandler(req)
        } catch {
            throw DiaryAIError.asrFailed(providerName, 0, error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if let fallbackReason = classifyQwenASRFallback(status: status, responseData: data) {
                throw QwenFallbackTrigger(reason: fallbackReason)
            }
            let detail = AIParser.extractServerError(from: data)
            throw DiaryAIError.asrFailed(providerName, status, detail)
        }

        guard let decoded = try? JSONDecoder().decode(QwenASRResponse.self, from: data),
              let firstChoice = decoded.choices?.first else {
            throw DiaryAIError.parseFailed(providerName, "转写响应无法解析")
        }
        let text = (firstChoice.message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw DiaryAIError.emptyTranscript(providerName)
        }
        // Fallback duration for 16kHz mono 16-bit PCM WAV (32 bytes/ms after 44-byte header).
        let fallbackMs = Int((Double(max(0, audioData.count - 44)) / 32.0).rounded())
        let durationMs: Int
        if let sec = decoded.audio_info?.seconds, sec.isFinite, sec > 0 {
            durationMs = Int((sec * 1000.0).rounded())
        } else {
            durationMs = fallbackMs
        }
        return DiaryASRResult(
            requestId: decoded.id ?? "",
            text: text,
            durationMs: durationMs,
            provider: .qwen
        )
    }

    // MARK: - Active Provider Chat: Understand / Correct / Multi-turn Draft Revision

    static func understand(
        rawText: String,
        source: DiaryEntrySource,
        existingDraft: DiaryDraft? = nil,
        expenseCategories: [String],
        incomeCategories: [String],
        now: Date = Date()
    ) async throws -> DiaryAIUnderstanding {
        // Saver mode: purely local confirmation card, ZERO AI network requests.
        if AIModeStore.current == .saver {
            return DiaryLocalUnderstanding.build(rawText: rawText, existingDraft: existingDraft, now: now)
        }
        let provider = AIParser.currentProvider
        let providerLabel = AIParser.displayName(for: provider)
        let key = AIParser.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw DiaryAIError.missingAPIKey(providerLabel) }
        guard let url = AIParser.resolveChatURL(for: provider) else {
            throw DiaryAIError.invalidEndpoint(providerLabel)
        }

        let modelName = AIParser.effectiveModel(for: provider)
        guard !modelName.isEmpty else {
            throw DiaryAIError.missingModel(providerLabel)
        }
        let isReasoner = modelName.lowercased().contains("reasoner")

        let allCats = (expenseCategories + incomeCategories).joined(separator: "、")
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = DiaryCalendar.shanghaiTimeZone
        fmt.dateFormat = "yyyy-MM-dd HH:mm EEE"
        let timeStr = fmt.string(from: now)

        let systemPrompt: String
        let userContent: String

        if let draft = existingDraft {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let existingBillsPayload = draft.billCandidates.map { b in
                [
                    "type": b.type == .income ? "收入" : "支出",
                    "amount": String(format: "%.2f", b.amountYuan),
                    "category": b.category,
                    "merchant": b.merchant,
                    "note": b.note,
                    "selected": b.isSelected ? "true" : "false",
                    "manually_edited": b.manuallyEdited ? "true" : "false",
                ]
            }
            let billsJSON = (try? encoder.encode(existingBillsPayload)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let lockHint = draft.diaryTextManuallyEdited
                ? "用户已手动编辑 diaryText，请原样保留 diaryText，不要改写正文；只在 summary 里提示已保留手改正文。"
                : "可根据改稿指令调整 diaryText。"

            systemPrompt = """
            你是「记一笔」的语音日记改稿助手。不闲聊、不追问、不编造。
            当前时间：\(timeStr)。可选账单分类：\(allCats)。
            用户正在修改一份尚未保存的日记草稿。请把用户的改稿指令作用到当前草稿上，输出严格 JSON，不要额外文字。
            硬规则：
            1. 改稿指令本身（如「把累死了删掉」「猪肝面是9块9不是19块9」「取消记账」「刚才那笔别记」「补充一句…」）绝不能写进 diaryText！
            2. \(lockHint)
            3. 如用户说取消记账/不要记那笔，billCandidates 返回 []（或删掉对应项）。
            4. 如用户补充或修改了明确金额的实际消费/收入，更新或新增 billCandidates 对应项；未明确金额绝不猜数。
            5. billCandidates.note 只写商品/商户/付款方式等账单信息，绝不写日记正文。
            6. 手动编辑标记 manually_edited=true 的账单候选不要擅自改写或删除，除非用户明确点名取消它。
            7. changeNote 用一句简短大白话说清楚改了什么（如「已把猪肝面金额改为 ¥9.90」「已删去“累死了”，保留其他内容」「已取消这笔待记账」）。
            JSON 字段：
            {
              "diaryText": "修订后的通顺日记正文",
              "mood": ["情绪标签，可空"],
              "topics": ["主题标签，可空"],
              "people": ["人物称呼，可空"],
              "billCandidates": [{"type":"支出或收入","amount":9.9,"category":"餐饮","merchant":"商户简称或空","note":"简短账单说明，禁写日记正文","confidence":"high"}],
              "uncertain": ["听不清或拿不准的片段，可空"],
              "summary": "一句话给用户核对",
              "changeNote": "一句话说明改了什么"
            }
            """

            userContent = """
            当前草稿 diaryText：
            \(draft.diaryText)

            当前 tags：mood=\(draft.mood.joined(separator: ",")) topics=\(draft.topics.joined(separator: ",")) people=\(draft.people.joined(separator: ","))
            当前 billCandidates：\(billsJSON)

            用户新发来的改稿指令（来源：\(source == .voice ? "语音转写" : "文字输入")）：
            \(rawText)
            """
        } else {
            systemPrompt = """
            你是「记一笔」的语音日记整理助手。不闲聊、不追问、不给心理咨询套话。
            当前时间：\(timeStr)。可选账单分类：\(allCats)。
            把用户的\(source == .voice ? "语音转写文本（可能有同音错别字、口语卡顿）" : "文字输入")整理为严格 JSON，不要输出多余说明。
            硬规则：
            1. diaryText：纠正明显错别字、补标点、顺畅表达，保留原本意思与口吻，绝不添油加醋、不编造没说过的事实。
            2. billCandidates：极度克制！只有当用户明确说到自己当期实际花了/收了多少钱（金额可直接确定）时才生成候选。
               以下情况 billCandidates 必须为空数组 []：没提金额的消费、历史价格回忆、假设消费、别人花的钱、金额听不清/含糊。绝不猜数、绝不追问金额！
            3. billCandidates.note 只写商品或简洁账单信息（例如「猪肝面」「打车回住处」），绝不写日记正文！category 必须从可选账单分类中选择，严禁把餐饮·早餐/餐饮·午餐/餐饮·晚餐/零食/水果/烟酒/交通·地铁/交通·充电/购物·数码/购物·服饰/日常·理发/日常·电费/AI/宠物/学习·考试合并成餐饮、交通、购物、日常或医疗！
            4. uncertain：听不清/可能是同音误识别的词或数字，没有就 []。
            5. summary：一句简短口语话给用户核对「我理解的是……」。
            6. mood/topics/people：轻量标签数组，可空；禁止医疗诊断词。
            JSON 字段：
            {
              "diaryText": "整理后的通顺日记",
              "mood": [],
              "topics": [],
              "people": [],
              "billCandidates": [{"type":"支出或收入","amount":9.9,"category":"餐饮","merchant":"","note":"","confidence":"high"}],
              "uncertain": [],
              "summary": "我理解的是……"
            }
            """
            userContent = rawText
        }

        let reply: AIChatReply
        do {
            reply = try await AITransport.sendChat(
                url: url,
                apiKey: key,
                options: AIChatOptions(
                    model: modelName,
                    messages: [.system(systemPrompt), .user(userContent)],
                    temperature: isReasoner ? nil : 0.2,
                    jsonObjectResponse: !isReasoner,
                    timeout: AIParser.timeoutInterval
                )
            )
        } catch AITransportError.http(let status, let detail) {
            throw DiaryAIError.httpError(providerLabel, status, detail)
        } catch AITransportError.transport(let detail) {
            throw DiaryAIError.httpError(providerLabel, 0, detail)
        } catch AITransportError.invalidResponse {
            throw DiaryAIError.parseFailed(providerLabel, "缺少模型回复内容")
        } catch AITransportError.requestBuildFailed {
            throw DiaryAIError.httpError(providerLabel, 0, "请求体构造失败")
        }
        guard let content = reply.content else {
            throw DiaryAIError.parseFailed(providerLabel, "缺少模型回复内容")
        }

        let cleaned = extractJSONObject(from: AIParser.stripCodeFence(content))
        guard let jsonData = cleaned.data(using: .utf8),
              var decoded = try? JSONDecoder().decode(DiaryAIUnderstanding.self, from: jsonData) else {
            throw DiaryAIError.parseFailed(providerLabel, "内容不是有效 JSON")
        }
        if decoded.diaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && existingDraft == nil {
            decoded.diaryText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if decoded.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.summary = existingDraft == nil ? "我理解的是下面这段内容，确认后再保存" : "已按你的指令更新草稿"
        }
        return decoded
    }

    // MARK: - Daily Digest Organization (Minimal Editing, Strict Anti-Hallucination Prompt)

    static func organizeDay(
        logicalDate: String,
        fragments: [DiaryEntry]
    ) async throws -> String {
        guard AIModeStore.current.allowsManualPureAI else {
            throw DiaryAIError.saverModeBlocked("AI 整理稿")
        }
        let provider = AIParser.currentProvider
        let providerLabel = AIParser.displayName(for: provider)
        let key = AIParser.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw DiaryAIError.missingAPIKey(providerLabel) }
        guard let url = AIParser.resolveChatURL(for: provider) else {
            throw DiaryAIError.invalidEndpoint(providerLabel)
        }

        let active = fragments
            .filter { !$0.isDeleted }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
            }
        guard DiaryDigestHelper.hasOrganizableText(in: active) else {
            throw DiaryAIError.noOrganizableText
        }

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = DiaryCalendar.shanghaiTimeZone
        fmt.dateFormat = "HH:mm"

        var lines: [String] = []
        for item in active {
            let t = fmt.string(from: item.createdAt)
            let body = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty && !item.photos.isEmpty {
                lines.append("[\(t)] \(body)（附\(item.photos.count)张照片）")
            } else if !body.isEmpty {
                lines.append("[\(t)] \(body)")
            } else if !item.photos.isEmpty {
                lines.append("[\(t)] （仅记录了\(item.photos.count)张照片，无文字）")
            }
        }

        let systemPrompt = """
        你是「记一笔」的日记整理器。用户一天会零散记下多条碎片记录，你的任务是把它们按时间顺序串联整理成一篇连贯的日记正文。

        硬约束（必须严格遵守）：
        1. 只允许：顺句、合并重复口头语、修正明显错别字/同音字、补充或调整必要标点、按时间顺序串联成自然段落。
        2. 禁止润色文采，禁止写散文腔、鸡汤腔、书面华丽辞藻。
        3. 禁止添加原文没有的事实、细节、情绪、感悟、评价或总结。
        4. 禁止修改任何数字、金额、时间点、人名、地名、店名。
        5. 保留用户的第一人称（“我”）和原有语气词适度，尽量保留他自己的表达方式。
        6. 对“仅记录了N张照片，无文字”或“附N张照片”的标记，不要编造照片内容，不要在正文里重复贴图片占位符。
        7. 只输出整理后的纯正文，不要标题、不要小标题、不要日期抬头、不要前缀或解释说明（如“整理如下：”）。
        """

        let userContent = """
        日期：\(logicalDate)
        以下是当天按时间排列的碎片原稿：
        \(lines.joined(separator: "\n"))
        """

        let modelName = AIParser.effectiveModel(for: provider)
        guard !modelName.isEmpty else {
            throw DiaryAIError.missingModel(providerLabel)
        }
        let isReasoner = modelName.lowercased().contains("reasoner")

        let reply: AIChatReply
        do {
            reply = try await AITransport.sendChat(
                url: url,
                apiKey: key,
                options: AIChatOptions(
                    model: modelName,
                    messages: [.system(systemPrompt), .user(userContent)],
                    temperature: isReasoner ? nil : 0.1,
                    timeout: AIParser.timeoutInterval
                )
            )
        } catch AITransportError.http(let status, let detail) {
            throw DiaryAIError.httpError(providerLabel, status, detail)
        } catch AITransportError.transport(let detail) {
            throw DiaryAIError.httpError(providerLabel, 0, detail)
        } catch AITransportError.invalidResponse {
            throw DiaryAIError.parseFailed(providerLabel, "缺少模型回复内容")
        } catch AITransportError.requestBuildFailed {
            throw DiaryAIError.httpError(providerLabel, 0, "请求体构造失败")
        }
        guard let content = reply.content else {
            throw DiaryAIError.parseFailed(providerLabel, "缺少模型回复内容")
        }

        let cleaned = AIParser.stripCodeFence(content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw DiaryAIError.parseFailed(providerLabel, "模型返回了空整理稿")
        }
        return cleaned
    }

    static func extractJSONObject(from text: String) -> String {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = s.firstIndex(of: "{"),
              let end = s.lastIndex(of: "}"),
              start <= end else {
            return s
        }
        return String(s[start...end])
    }
}

// MARK: - Local Confirmation Card Builder (Saver Mode — ZERO AI calls)

enum DiaryLocalUnderstanding {
    private static let explicitPayPattern = #"(?:花了|付了|买了|实付|消费了?|支付了?|打车花了|吃饭花了|共花了?)\s*[¥￥]?\s*(\d{1,5}(?:\.\d{1,2})?)\s*(?:元|块)?"#
    private static let rejectBillKeywords = ["如果", "要是", "打算", "准备", "假设", "预算", "大概", "左右", "以前", "去年", "同事", "别人", "他花了", "她花了", "多少钱", "?", "？"]

    static func build(rawText: String, existingDraft: DiaryDraft?, now: Date = Date()) -> DiaryAIUnderstanding {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        var diaryBody = trimmed
        var changeNote: String? = nil
        var bills: [DiaryAIBillCandidate] = []

        if let existing = existingDraft {
            if !existing.diaryTextManuallyEdited {
                diaryBody = existing.diaryText.isEmpty ? trimmed : (existing.diaryText + "\n" + trimmed)
            } else {
                diaryBody = existing.diaryText
            }
            changeNote = "省钱模式：已本地追加内容，未调用 AI"
        }

        // Strict rule: NEVER emit a bill candidate unless an explicit positive amount was stated!
        let hasReject = rejectBillKeywords.contains { trimmed.contains($0) }
        if !hasReject,
           let re = try? NSRegularExpression(pattern: explicitPayPattern),
           let m = re.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           m.numberOfRanges > 1,
           let r = Range(m.range(at: 1), in: trimmed),
           let amount = Double(trimmed[r]),
           amount > 0, amount < 50_000 {
            let resolved = CategoryResolver.resolve(
                merchant: "",
                product: trimmed,
                note: "",
                type: .expense,
                date: now,
                userRules: CategoryRuleStore.shared.activeRules
            )
            bills.append(DiaryAIBillCandidate(
                type: "支出",
                amount: amount,
                category: resolved.category,
                merchant: "",
                note: "", // Never copy diary body into bill note!
                confidence: "high"
            ))
        }

        return DiaryAIUnderstanding(
            diaryText: diaryBody,
            mood: [],
            topics: [],
            people: [],
            billCandidates: bills,
            uncertain: [],
            summary: existingDraft == nil
                ? "省钱模式（本地整理）：确认后才会保存，没提到明确金额不出现记账。"
                : (changeNote ?? "已本地更新草稿，确认后保存。"),
            changeNote: changeNote
        )
    }
}
