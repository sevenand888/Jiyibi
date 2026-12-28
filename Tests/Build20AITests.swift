// Build 20 AI settings refactor, unified timeout, custom profiles,
// silent WAV ASR test, and parser guardrail unit tests.
// Fictional data and placeholder keys only; no network or microphone is used.
import Foundation
import Testing
@testable import Bookkeeping

struct Build20AITests {
    private func shanghaiDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func shanghaiYMD(_ date: Date) -> (Int, Int, Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return (c.year!, c.month!, c.day!)
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "org.jiyibi.tests.build20.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func httpResp(_ url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private final class RequestCaptureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []

        func append(_ req: URLRequest) {
            lock.lock()
            _requests.append(req)
            lock.unlock()
        }

        var all: [URLRequest] {
            lock.lock(); defer { lock.unlock() }
            return _requests
        }
    }

    private final class FakeKeychainBox: @unchecked Sendable {
        private let lock = NSLock()
        private var store: [String: String] = [:]
        var failNextSet = false

        func get(_ key: String) -> String {
            lock.lock(); defer { lock.unlock() }
            return store[key] ?? ""
        }

        func set(_ value: String, key: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if failNextSet {
                failNextSet = false
                return false
            }
            store[key] = value
            return true
        }

        func delete(_ key: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            store.removeValue(forKey: key)
            return true
        }
    }

    // MARK: - Task 1: Qwen thinking stays enabled & catalog pricing preserved

    @Test func qwenPlusChatRequestKeepsDefaultThinking() throws {
        let req = try AITransport.chatRequest(
            url: URL(string: "https://example.invalid/chat/completions")!,
            apiKey: "dummy-key",
            options: AIChatOptions(
                model: "qwen3.7-plus",
                messages: [.system("sys"), .user("hi")],
                temperature: 0,
                jsonObjectResponse: true,
                timeout: 600
            )
        )
        #expect(req.timeoutInterval == 600)
        let rawBody = try #require(req.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: rawBody) as? [String: Any])
        #expect(body["chat_template_kwargs"] == nil)
    }

    @Test func qwenCatalogAndPresetsKeepPriceFixes() {
        #expect(AIModelCatalog.meta(for: "qwen3.8-plus", provider: .qwen, purpose: .chat) == nil)
        let plus = AIModelCatalog.meta(for: "qwen3.7-plus", provider: .qwen, purpose: .chat)
        #expect(plus?.badge?.contains("2/8 元") == true)
        let flash = AIModelCatalog.meta(for: "qwen3.8-flash", provider: .qwen, purpose: .chat)
        #expect(flash?.badge?.contains("0.8/2.4 元") == true)

        let presetIDs = AIProvider.qwen.presetModels.map(\.id)
        #expect(!presetIDs.contains("qwen3.8-plus"))
        #expect(presetIDs.contains("qwen3.7-plus"))
    }

    // MARK: - Task 2: Unified AI timeout setting

    @Test func timeoutDefaultsClampsAndPersists() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(AIParser.defaultTimeoutSeconds == 600)
        #expect(AIParser.readTimeoutSeconds(defaults: defaults) == 600)
        #expect(AIParser.formatTimeoutLabel(600) == "10 分钟")
        #expect(AIParser.formatTimeoutLabel(90) == "90 秒")

        AIParser.writeTimeoutSeconds(5, defaults: defaults)
        #expect(AIParser.readTimeoutSeconds(defaults: defaults) == 30)

        AIParser.writeTimeoutSeconds(9999, defaults: defaults)
        #expect(AIParser.readTimeoutSeconds(defaults: defaults) == 1800)

        AIParser.writeTimeoutSeconds(420, defaults: defaults)
        #expect(AIParser.readTimeoutSeconds(defaults: defaults) == 420)

        defaults.set(0, forKey: AIParser.timeoutDefaultsKey)
        #expect(AIParser.readTimeoutSeconds(defaults: defaults) == 600)
    }

    @Test func aiRequestsUseConfiguredTimeout() async throws {
        let box = RequestCaptureBox()
        let expectedTimeout: TimeInterval = 777

        let chatRes = await AIParser.testConnection(
            provider: .custom,
            baseURLOverride: "https://example.invalid/v1",
            modelOverride: "demo-model",
            apiKeyOverride: "dummy-key",
            displayNameOverride: "公司中转",
            timeout: expectedTimeout,
            handler: { req in
                box.append(req)
                let body = Data(#"{"choices":[{"message":{"content":"OK"}}]}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(chatRes.success == true)
        #expect(box.all.last?.timeoutInterval == expectedTimeout)

        let samples = [
            CategoryLearningSample(clue: "示例咖啡", type: .expense, category: "餐饮"),
            CategoryLearningSample(clue: "示例咖啡", type: .expense, category: "餐饮"),
        ]
        _ = try await CategoryRuleLearner.propose(
            samples: samples,
            available: ["餐饮", "零食"],
            url: URL(string: "https://example.invalid/chat/completions")!,
            apiKey: "dummy-key",
            model: "demo-model",
            timeout: expectedTimeout,
            handler: { req in
                box.append(req)
                let body = Data(#"{"choices":[{"message":{"content":"{\"pattern\":\"示例咖啡\",\"category\":\"餐饮\",\"matchType\":\"exact\",\"confidence\":0.99,\"reason\":\"重复确认\"}"}}]}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(box.all.last?.timeoutInterval == expectedTimeout)

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiyibi-b20-timeout-\(UUID().uuidString.lowercased()).wav")
        try DiaryAI.makeSilentWAVData(durationSeconds: 0.5).write(to: wavURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let statusSuite = "org.jiyibi.tests.b20.status.\(UUID().uuidString)"
        let statusDefaults = UserDefaults(suiteName: statusSuite)!
        defer { statusDefaults.removePersistentDomain(forName: statusSuite) }

        _ = try await DiaryAI.transcribe(
            fileURL: wavURL,
            mode: .balanced,
            asrChoice: .qwen,
            chatProvider: .qwen,
            statusStore: ASRStatusStore(defaults: statusDefaults),
            apiKeyLookup: { $0 == .qwen ? "dummy-qwen" : "" },
            timeout: expectedTimeout,
            httpHandler: { req in
                box.append(req)
                let body = Data(#"{"id":"q1","choices":[{"message":{"content":"测试文本"}}]}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(box.all.last?.timeoutInterval == expectedTimeout)
    }

    // MARK: - Task 3: Custom AI profiles, migration & silent WAV ASR test

    @Test func legacyCustomConfigMigratesWithoutLosingKeyAndRetriesOnWriteFailure() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let kc = FakeKeychainBox()

        defaults.set(AIProvider.custom.rawValue, forKey: AIParser.providerDefaultsKey)
        defaults.set("https://relay.example.invalid/v1", forKey: AIProvider.custom.baseURLDefaultsKey)
        defaults.set("gpt-demo", forKey: AIProvider.custom.modelDefaultsKey)
        _ = kc.set("LEGACY_SECRET_TOKEN", key: AIProvider.custom.keychainAccount)

        // First attempt fails Keychain write -> must NOT mark migrated.
        kc.failNextSet = true
        AIParser.migrateCustomProfilesIfNeeded(
            defaults: defaults,
            keychainGet: { kc.get($0) },
            keychainSet: { kc.set($0, key: $1) }
        )
        #expect(defaults.bool(forKey: AIParser.customProfilesMigratedKey) == false)

        // Second attempt succeeds -> profile created, key copied, legacy backup untouched.
        AIParser.migrateCustomProfilesIfNeeded(
            defaults: defaults,
            keychainGet: { kc.get($0) },
            keychainSet: { kc.set($0, key: $1) }
        )
        #expect(defaults.bool(forKey: AIParser.customProfilesMigratedKey) == true)
        let profiles = AIParser.customProfiles(defaults: defaults)
        #expect(profiles.count == 1)
        #expect(profiles[0].displayName == "自定义")
        #expect(profiles[0].baseURL == "https://relay.example.invalid/v1")
        #expect(profiles[0].model == "gpt-demo")
        #expect(kc.get(profiles[0].keychainAccount) == "LEGACY_SECRET_TOKEN")
        #expect(kc.get(AIProvider.custom.keychainAccount) == "LEGACY_SECRET_TOKEN")

        // Verify no API key is persisted in UserDefaults JSON.
        let jsonData = defaults.data(forKey: AIParser.customProfilesDefaultsKey) ?? Data()
        let jsonText = String(decoding: jsonData, as: UTF8.self)
        #expect(!jsonText.contains("LEGACY_SECRET_TOKEN"))

        // Idempotent on repeat calls.
        AIParser.migrateCustomProfilesIfNeeded(
            defaults: defaults,
            keychainGet: { kc.get($0) },
            keychainSet: { kc.set($0, key: $1) }
        )
        #expect(AIParser.customProfiles(defaults: defaults).count == 1)
    }

    @Test func customProfilesAddRenameSwitchAndDelete() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let kc = FakeKeychainBox()

        let first = AIParser.addCustomProfile(
            name: "公司中转",
            baseURL: "https://corp.example.invalid/v1",
            model: "corp-model",
            apiKey: "KEY_ONE",
            selectImmediately: true,
            defaults: defaults,
            keychainSet: { kc.set($0, key: $1) },
            keychainGet: { kc.get($0) }
        )
        #expect(first.keySaved == true)
        #expect(defaults.string(forKey: AIParser.providerDefaultsKey) == AIProvider.custom.rawValue)

        let second = AIParser.addCustomProfile(
            name: "便宜 flash",
            baseURL: "https://cheap.example.invalid/v1",
            model: "flash-model",
            apiKey: "KEY_TWO",
            selectImmediately: true,
            defaults: defaults,
            keychainSet: { kc.set($0, key: $1) },
            keychainGet: { kc.get($0) }
        )
        #expect(kc.get(first.profile.keychainAccount) == "KEY_ONE")
        #expect(kc.get(second.profile.keychainAccount) == "KEY_TWO")

        // Rename second profile
        var renamed = second.profile
        renamed.name = "测试中转"
        AIParser.updateCustomProfile(renamed, defaults: defaults)
        #expect(AIParser.activeCustomProfile(defaults: defaults)?.displayName == "测试中转")

        // Delete non-active first profile -> active stays custom second profile
        let delFirst = AIParser.deleteCustomProfile(
            id: first.profile.id,
            fallbackProvider: .qwen,
            defaults: defaults,
            keychainDelete: { kc.delete($0) }
        )
        #expect(delFirst.switchedToFallback == false)
        #expect(kc.get(first.profile.keychainAccount).isEmpty)
        #expect(defaults.string(forKey: AIParser.providerDefaultsKey) == AIProvider.custom.rawValue)

        // Delete active second profile -> switches back to Qwen
        let delSecond = AIParser.deleteCustomProfile(
            id: second.profile.id,
            fallbackProvider: .qwen,
            defaults: defaults,
            keychainDelete: { kc.delete($0) }
        )
        #expect(delSecond.switchedToFallback == true)
        #expect(kc.get(second.profile.keychainAccount).isEmpty)
        #expect(defaults.string(forKey: AIParser.providerDefaultsKey) == AIProvider.qwen.rawValue)
    }

    @Test func bundledASRTestAudioAndKeywordVerification() async throws {
        // Keep silent WAV helper verified for existing temp-file unit tests
        let wav = DiaryAI.makeSilentWAVData(durationSeconds: 1.0, sampleRate: 16000)
        #expect(wav.count == 44 + 32_000)
        #expect(String(decoding: wav[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: wav[12..<16], as: UTF8.self) == "fmt ")
        #expect(String(decoding: wav[36..<40], as: UTF8.self) == "data")

        // Bundled Chinese speech test clip decodes to ~4-6s 16kHz mono 16-bit PCM WAV
        let bundledURL = try #require(Bundle.main.url(forResource: "asr_test", withExtension: "m4a"))
        let bundledData = try Data(contentsOf: bundledURL)
        #expect(bundledData.count > 5_000 && bundledData.count < 200_000)

        let testWAV = try DiaryAI.loadBundledASRTestWAVData()
        #expect(String(decoding: testWAV[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: testWAV[8..<12], as: UTF8.self) == "WAVE")
        // 32,000 bytes/sec at 16kHz mono PCM16; expect roughly 3.5-7 seconds
        let pcmBytes = testWAV.count - 44
        #expect(pcmBytes > 32_000 * 3 && pcmBytes < 32_000 * 8)

        let box = RequestCaptureBox()

        // Qwen HTTP 200 matching keyword -> success with transcript & elapsedMs
        let qwenOK = await DiaryAI.testASRConnection(
            provider: .qwen,
            baseURLOverride: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            modelOverride: "qwen3-asr-flash",
            apiKeyOverride: "DUMMY_QWEN",
            timeout: 300,
            httpHandler: { req in
                box.append(req)
                let body = Data(#"{"id":"q-test","choices":[{"message":{"content":"正在测试语音转文字的音频，作者微信hs888p"}}]}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(qwenOK.success == true)
        #expect(qwenOK.message.contains("qwen3-asr-flash"))
        #expect(qwenOK.transcript == "正在测试语音转文字的音频，作者微信hs888p")
        #expect(qwenOK.elapsedMs != nil)
        #expect(box.all.last?.timeoutInterval == 300)

        // Qwen HTTP 200 empty transcript -> failure warning possible wrong protocol
        let qwenEmpty = await DiaryAI.testASRConnection(
            provider: .qwen,
            baseURLOverride: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            modelOverride: "qwen3-asr-flash",
            apiKeyOverride: "DUMMY_QWEN",
            timeout: 300,
            httpHandler: { req in
                box.append(req)
                let body = Data(#"{"id":"q-test","choices":[{"message":{"content":""}}]}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(qwenEmpty.success == false)
        #expect(qwenEmpty.message.contains(DiaryAI.asrTestNoTextMessage))
        #expect(qwenEmpty.transcript == "")
        let emptyLines = DiaryAI.asrTestComparisonLines(transcript: "")
        #expect(emptyLines.expected == "正确答案：正在测试语音转文字的音频，作者微信hs888p")
        #expect(emptyLines.actual == "转写结果：（空文本）")

        // Minor variance on WeChat ID (e.g. a device hearing "hs888p" as "hs888g" or "vxhs888g")
        // MUST still pass verification while surfacing both lines for human comparison.
        let varianceText = "正在测试语音转文字的音频，作者微信vxhs888g"
        let varianceRes = DiaryAI.evaluateASRTestTranscript(varianceText, modelLabel: "qwen3-omni-flash", elapsedMs: 615)
        #expect(varianceRes.success == true)
        #expect(varianceRes.transcript == varianceText)
        #expect(varianceRes.elapsedMs == 615)
        #expect(varianceRes.message.contains("615 ms"))
        let hs888gRes = DiaryAI.evaluateASRTestTranscript("正在测试语音转文字的音频，作者微信hs888g", modelLabel: "qwen3.8-omni-flash", elapsedMs: 5000)
        #expect(hs888gRes.success == true)
        let varianceLines = DiaryAI.asrTestComparisonLines(transcript: varianceText)
        #expect(DiaryAI.asrTestExpectedPhrase == "正在测试语音转文字的音频，作者微信hs888p")
        #expect(varianceLines.expected == "正确答案：正在测试语音转文字的音频，作者微信hs888p")
        #expect(varianceLines.actual == "转写结果：正在测试语音转文字的音频，作者微信vxhs888g")

        // Real-device chat-style refusal reply (audio swallowed by relay) MUST fail even if keywords appear.
        let refusalSamples = [
            "没看到音频文件…hs888t",
            "我没有看到音频文件，无法帮您完成测试语音转文字。",
            "抱歉，我听不到音频内容，请上传有效的音频文件。",
            "Unable to process audio input for this test.",
        ]
        for sample in refusalSamples {
            let res = DiaryAI.evaluateASRTestTranscript(sample, modelLabel: "qwen3.8-omni-flash", elapsedMs: 10600)
            #expect(res.success == false)
            #expect(res.message.contains(DiaryAI.asrTestSuspiciousReplyMessage))
            #expect(res.transcript == sample)
            #expect(res.elapsedMs == 10600)
        }

        // Reply significantly longer than expected phrase (> 2x) MUST fail even when keywords appear.
        let longReply = "好的，我已经收到您的请求。关于正在测试语音转文字的音频，这里为您整理了详细说明，如需进一步帮助请随时告诉我。"
        #expect(longReply.count > DiaryAI.asrTestExpectedPhrase.count * 2)
        let longRes = DiaryAI.evaluateASRTestTranscript(longReply, modelLabel: "qwen3.8-omni-flash", elapsedMs: 8200)
        #expect(longRes.success == false)
        #expect(longRes.message.contains(DiaryAI.asrTestSuspiciousReplyMessage))
        #expect(longRes.message.contains("过长"))
        #expect(longRes.transcript == longReply)

        // Qwen HTTP 200 non-empty transcript without expected keywords -> failure warning
        let qwenNoKeyword = await DiaryAI.testASRConnection(
            provider: .qwen,
            baseURLOverride: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            modelOverride: "qwen3-asr-flash",
            apiKeyOverride: "DUMMY_QWEN",
            timeout: 300,
            httpHandler: { req in
                box.append(req)
                let body = Data(#"{"id":"q-test","choices":[{"message":{"content":"你好世界"}}]}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(qwenNoKeyword.success == false)
        #expect(qwenNoKeyword.message.contains(DiaryAI.asrTestNoTextMessage))
        #expect(qwenNoKeyword.transcript == "你好世界")

        // Qwen HTTP 401 -> failure with model name & reason, no fallback to DeepSeek
        let countBefore = box.all.count
        let qwenFail = await DiaryAI.testASRConnection(
            provider: .qwen,
            baseURLOverride: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            modelOverride: "qwen3-asr-flash",
            apiKeyOverride: "BAD_KEY",
            timeout: 300,
            httpHandler: { req in
                box.append(req)
                let body = Data(#"{"error":{"message":"invalid api key"}}"#.utf8)
                return (body, httpResp(req.url!, status: 401))
            }
        )
        #expect(qwenFail.success == false)
        #expect(qwenFail.message.contains("qwen3-asr-flash"))
        #expect(qwenFail.message.contains("401"))
        #expect(box.all.count == countBefore + 1)

        // DeepSeek HTTP 200 empty transcript -> failure naming DeepSeek ASR + protocol hint
        let dsEmpty = await DiaryAI.testASRConnection(
            provider: .deepseek,
            baseURLOverride: "https://api.deepseek.com",
            apiKeyOverride: "DUMMY_DS",
            timeout: 240,
            httpHandler: { req in
                box.append(req)
                let body = Data(#"{"request_id":"d-test","text":""}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(dsEmpty.success == false)
        #expect(dsEmpty.message.contains("DeepSeek ASR"))
        #expect(dsEmpty.message.contains(DiaryAI.asrTestNoTextMessage))
        #expect(box.all.last?.timeoutInterval == 240)

        // DeepSeek HTTP 200 matching keyword -> success
        let dsOK = await DiaryAI.testASRConnection(
            provider: .deepseek,
            baseURLOverride: "https://api.deepseek.com",
            apiKeyOverride: "DUMMY_DS",
            timeout: 240,
            httpHandler: { req in
                let body = Data(#"{"request_id":"d-test","text":"语音转文字测试"}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(dsOK.success == true)
        #expect(dsOK.transcript == "语音转文字测试")
    }

    @MainActor
    @Test func aiSettingsModalPresenterManagesSingleSession() {
        let presenter = AISettingsModalPresenter()
        #expect(presenter.modelPicker == nil)

        var selected: [String] = []
        let req = ModelPickerRequest(
            provider: .custom,
            customProfileID: nil,
            displayName: "自定义",
            purpose: .asr,
            models: ["qwen3-omni-flash", "whisper-1"],
            currentModel: "qwen3-omni-flash"
        )
        presenter.modelPicker = .init(request: req) { chosen in
            selected.append(chosen)
        }
        #expect(presenter.modelPicker?.request.id == req.id)
        #expect(presenter.modelPicker?.request.models.count == 2)

        presenter.modelPicker?.onSelect("whisper-1")
        #expect(selected == ["whisper-1"])

        presenter.modelPicker = nil
        #expect(presenter.modelPicker == nil)
    }

    // MARK: - Task 4: Prompt hard rules & local fallback guardrails

    @Test func parsePromptIncludesHardRules() {
        let ref = shanghaiDate(2026, 12, 23, 19, 0)
        let prompt = AIParser.buildParseSystemPrompt(chat: true, referenceDate: ref)
        #expect(prompt.contains("有效期"))
        #expect(prompt.contains("未来日期"))
        #expect(prompt.contains("赠送好友"))
        #expect(prompt.contains("再来一单"))
        #expect(prompt.contains("去使用"))
        #expect(prompt.contains("19.62"))
        #expect(prompt.contains("距你"))
    }

    @Test func duckHeadGroupBuyLocalFallbackMatchesAllGuardrails() {
        let ref = shanghaiDate(2026, 12, 23, 19, 30)
        let sample = """
        这两个鸭头订单记作今日晚饭
        照片文字：
        我的订单
        示例卤味鸭头(中心店)
        待使用
        有效期至 2027-12-18 23:59
        距你 8.3km
        ¥9.81
        赠送好友 再来一单 去使用
        塔斯汀汉堡(中心店)
        待使用
        有效期至 2027-12-30 23:59
        ¥18.08
        再来一单 去使用
        示例卤味鸭头(中心店)
        待使用
        申请退款 有效期至 2027-12-18
        ¥9.81
        赠送好友 去使用
        """
        let (bill, hasDate) = BillParser.parseChatLocal(sample, referenceDate: ref)
        #expect(hasDate == true)
        #expect(bill.type == .expense)
        #expect(bill.amountCents == 1962)
        #expect(bill.category == "餐饮·晚餐")
        #expect(shanghaiYMD(bill.date) == (2026, 12, 23))
        #expect(bill.product == "鸭头 ×2")
        #expect(!bill.product.contains("距你"))
        #expect(!bill.product.contains("km"))
        #expect(!bill.product.contains("赠送好友"))
        #expect(!bill.product.contains("塔斯汀"))
        #expect(!bill.merchant.contains("距你"))
        #expect(!bill.merchant.contains("有效期"))
    }

    @Test func standaloneGroupBuyAndFutureDatesAndIncomeSignals() {
        let ref = shanghaiDate(2026, 12, 23, 19, 30)

        let groupBuyOCR = """
        团购订单
        示例卤味鸭头
        待使用
        有效期至 2027-12-18 23:59
        收款方 示例餐饮
        申请退款
        距你 8.3km
        实付 ¥9.81
        赠送好友 再来一单 去使用
        """
        let parsedOrder = BillParser.parse(groupBuyOCR, referenceDate: ref)
        #expect(parsedOrder.type == .expense)
        #expect(parsedOrder.amountCents == 981)
        #expect(shanghaiYMD(parsedOrder.date) == (2026, 12, 23))

        let (chatFuture, _) = BillParser.parseChatLocal("有效期至 2027-12-18 买奶茶 ¥15", referenceDate: ref)
        #expect(chatFuture.type == .expense)
        #expect(shanghaiYMD(chatFuture.date) == (2026, 12, 23))

        // True income semantics still classify as income
        #expect(BillParser.detectType(in: "工资已到账 ¥8000.00") == .income)
        #expect(BillParser.detectType(in: "退款到账 ¥19.62") == .income)
        #expect(BillParser.detectType(in: "收到转账 ¥200.00") == .income)

        #expect(BillParser.isFutureDate(shanghaiDate(2026, 12, 24, 0, 1), relativeTo: ref) == true)
        #expect(BillParser.isFutureDate(shanghaiDate(2026, 12, 23, 23, 59), relativeTo: ref) == false)
    }

    @Test func merchantNameCorrectionDetected() {
        let intent = ChatCorrection.detect("商户名是牛呀鸭衢州鸭头，详情分别是鸭脖和鸭锁骨", hasPreviousContext: true)
        #expect(intent != nil)
        #expect(intent?.field == .merchant)
    }

    // MARK: - Build 23: Custom OpenAI-compatible ASR Provider

    @Test func asrProviderRawValueRoundtripAndOrder() {
        #expect(ASRProvider.allCases == [.followAI, .deepseek, .qwen, .custom])
        #expect(ASRProvider.custom.rawValue == "custom")
        #expect(ASRProvider.custom.pickerTitle == "自定义")
        #expect(ASRProvider.custom.shortName == "自定义")
        for provider in ASRProvider.allCases {
            #expect(ASRProvider(rawValue: provider.rawValue) == provider)
        }
        #expect(ASRProvider(rawValue: "unknown") == nil)
    }

    @Test func customASRBaseURLNormalization() {
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid")?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid/")?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid///")?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid/v1")?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid/v1/")?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid/openai/v1/")?.absoluteString == "https://relay.example.invalid/openai/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid/v1/audio/transcriptions")?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid/v1/audio/transcriptions/")?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://relay.example.invalid/audio/transcriptions")?.absoluteString == "https://relay.example.invalid/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "http://127.0.0.1:8080")?.absoluteString == "http://127.0.0.1:8080/v1/audio/transcriptions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "") == nil)
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "   ") == nil)
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "ftp://relay.example.invalid/v1") == nil)
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "not a url") == nil)

        #expect(AIModelCatalog.resolveModelsURL(for: .custom, baseURLOverride: "https://relay.example.invalid/v1/audio/transcriptions")?.absoluteString == "https://relay.example.invalid/v1/models")
        #expect(AIModelCatalog.resolveModelsURL(for: .custom, baseURLOverride: "https://relay.example.invalid/v1")?.absoluteString == "https://relay.example.invalid/v1/models")
        #expect(AIModelCatalog.resolveModelsURL(for: .custom, baseURLOverride: "https://relay.example.invalid/audio/transcriptions")?.absoluteString == "https://relay.example.invalid/models")
        // Custom ASR bare-host base resolves to /v1/audio/transcriptions, so model fetch must hit /v1/models.
        #expect(AIModelCatalog.resolveModelsURL(for: .custom, baseURLOverride: "https://relay.example.invalid", assumeV1Base: true)?.absoluteString == "https://relay.example.invalid/v1/models")
        #expect(AIModelCatalog.resolveModelsURL(for: .custom, baseURLOverride: "https://relay.example.invalid/v1", assumeV1Base: true)?.absoluteString == "https://relay.example.invalid/v1/models")
        #expect(AIModelCatalog.resolveModelsURL(for: .custom, baseURLOverride: "https://relay.example.invalid")?.absoluteString == "https://relay.example.invalid/models")
    }

    @Test func customASRConfigCompletenessAndFollowResolution() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let kc = FakeKeychainBox()

        #expect(AIParser.isCustomASRConfigured(baseURL: "", model: "whisper-1", apiKey: "k") == false)
        #expect(AIParser.isCustomASRConfigured(baseURL: "not-a-url", model: "whisper-1", apiKey: "k") == false)
        #expect(AIParser.isCustomASRConfigured(baseURL: "https://relay.example.invalid/v1", model: "  ", apiKey: "k") == false)
        #expect(AIParser.isCustomASRConfigured(baseURL: "https://relay.example.invalid/v1", model: "whisper-1", apiKey: " ") == false)
        #expect(AIParser.isCustomASRConfigured(baseURL: "https://relay.example.invalid", model: "whisper-1", apiKey: "dummy-asr-key") == true)

        AIParser.setCustomASRBaseURL(" https://relay.example.invalid/v1/ ", defaults: defaults)
        AIParser.setCustomASRModel(" whisper-1 ", defaults: defaults)
        #expect(AIParser.isCustomASRConfigured(defaults: defaults, keychainGet: { kc.get($0) }) == false)

        let saved = AIParser.setCustomASRAPIKey(
            "DUMMY_ASR_SECRET",
            keychainSet: { kc.set($0, key: $1) },
            keychainGet: { kc.get($0) }
        )
        #expect(saved == true)
        #expect(AIParser.isCustomASRConfigured(defaults: defaults, keychainGet: { kc.get($0) }) == true)
        #expect(kc.get(AIParser.customASRAPIKeyAccount) == "DUMMY_ASR_SECRET")
        let allDefaults = defaults.dictionaryRepresentation()
        #expect(!allDefaults.values.contains(where: { String(describing: $0).contains("DUMMY_ASR_SECRET") }))

        #expect(AIParser.effectiveASRProvider(asrChoice: .custom, chatProvider: .qwen, isCustomASRConfigured: false) == .custom)
        #expect(AIParser.effectiveASRProvider(asrChoice: .followAI, chatProvider: .custom, isCustomASRConfigured: false) == nil)
        #expect(AIParser.effectiveASRProvider(asrChoice: .followAI, chatProvider: .custom, isCustomASRConfigured: true) == .custom)
        #expect(AIParser.effectiveASRProvider(asrChoice: .followAI, chatProvider: .qwen, isCustomASRConfigured: true) == .qwen)
        #expect(AIParser.effectiveASRProvider(asrChoice: .followAI, chatProvider: .deepseek, isCustomASRConfigured: true) == .deepseek)
    }

    @Test func customASRTranscribeRoutingErrorsAndSilentWAVTest() async throws {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiyibi-b23-custom-asr-\(UUID().uuidString.lowercased()).wav")
        try DiaryAI.makeSilentWAVData(durationSeconds: 0.5).write(to: wavURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let statusSuite = "org.jiyibi.tests.b23.status.\(UUID().uuidString)"
        let statusDefaults = UserDefaults(suiteName: statusSuite)!
        defer { statusDefaults.removePersistentDomain(forName: statusSuite) }
        let statusStore = ASRStatusStore(defaults: statusDefaults)
        let box = RequestCaptureBox()

        // 1) Follow custom chat with complete custom ASR config routes to custom endpoint with multipart model + file
        let followed = try await DiaryAI.transcribe(
            fileURL: wavURL,
            mode: .balanced,
            asrChoice: .followAI,
            chatProvider: .custom,
            statusStore: statusStore,
            apiKeyLookup: { $0 == .custom ? "DUMMY_CUSTOM_KEY" : "" },
            customASRBaseURL: "https://relay.example.invalid/v1/",
            customASRModel: "gpt-4o-transcribe",
            timeout: 555,
            httpHandler: { req in
                box.append(req)
                let body = Data(#"{"text":"午餐花了二十五元","duration":1.2}"#.utf8)
                return (body, httpResp(req.url!, status: 200))
            }
        )
        #expect(followed.provider == .custom)
        #expect(followed.text == "午餐花了二十五元")
        #expect(followed.durationMs == 1200)
        #expect(followed.fallbackNotice == nil)
        let captured = try #require(box.all.last)
        #expect(captured.url?.absoluteString == "https://relay.example.invalid/v1/audio/transcriptions")
        #expect(captured.httpMethod == "POST")
        #expect(captured.timeoutInterval == 555)
        #expect(captured.value(forHTTPHeaderField: "Authorization") == "Bearer DUMMY_CUSTOM_KEY")
        let contentType = captured.value(forHTTPHeaderField: "Content-Type") ?? ""
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let bodyText = String(decoding: captured.httpBody ?? Data(), as: UTF8.self)
        #expect(bodyText.contains("name=\"model\"\r\n\r\ngpt-4o-transcribe"))
        #expect(bodyText.contains("name=\"file\"; filename=\"voice.wav\""))

        // 2) Follow custom chat when custom ASR config is incomplete -> throws unsupportedFollowASRForCustom
        do {
            _ = try await DiaryAI.transcribe(
                fileURL: wavURL,
                mode: .balanced,
                asrChoice: .followAI,
                chatProvider: .custom,
                statusStore: statusStore,
                apiKeyLookup: { _ in "" },
                customASRBaseURL: "https://relay.example.invalid/v1",
                customASRModel: "whisper-1",
                httpHandler: { req in
                    box.append(req)
                    return (Data(#"{"text":"should not send"}"#.utf8), httpResp(req.url!, status: 200))
                }
            )
            Issue.record("Expected unsupportedFollowASRForCustom when custom ASR is incomplete")
        } catch DiaryAIError.unsupportedFollowASRForCustom {
            // expected
        }

        // 3) Explicit custom missing URL / model / key errors
        do {
            _ = try await DiaryAI.transcribe(
                fileURL: wavURL, mode: .balanced, asrChoice: .custom, chatProvider: .qwen,
                statusStore: statusStore, apiKeyLookup: { _ in "K" },
                customASRBaseURL: "", customASRModel: "whisper-1",
                httpHandler: { req in (Data(), httpResp(req.url!, status: 200)) }
            )
            Issue.record("Expected missingASRBaseURL")
        } catch DiaryAIError.missingASRBaseURL {
            // expected
        }

        do {
            _ = try await DiaryAI.transcribe(
                fileURL: wavURL, mode: .balanced, asrChoice: .custom, chatProvider: .qwen,
                statusStore: statusStore, apiKeyLookup: { _ in "K" },
                customASRBaseURL: "https://relay.example.invalid", customASRModel: "",
                httpHandler: { req in (Data(), httpResp(req.url!, status: 200)) }
            )
            Issue.record("Expected missingModel")
        } catch DiaryAIError.missingModel {
            // expected
        }

        do {
            _ = try await DiaryAI.transcribe(
                fileURL: wavURL, mode: .balanced, asrChoice: .custom, chatProvider: .qwen,
                statusStore: statusStore, apiKeyLookup: { $0 == .deepseek ? "DS_KEY" : "" },
                customASRBaseURL: "https://relay.example.invalid", customASRModel: "whisper-1",
                httpHandler: { req in
                    box.append(req)
                    return (Data(), httpResp(req.url!, status: 200))
                }
            )
            Issue.record("Expected missingASRKey without fallback")
        } catch DiaryAIError.missingASRKey {
            // expected
        }

        // 4) Non-200 HTTP error does NOT fall back to DeepSeek/Qwen
        let countBeforeFail = box.all.count
        do {
            _ = try await DiaryAI.transcribe(
                fileURL: wavURL, mode: .balanced, asrChoice: .custom, chatProvider: .qwen,
                statusStore: statusStore,
                apiKeyLookup: { _ in "DUMMY_KEY" },
                customASRBaseURL: "https://relay.example.invalid",
                customASRModel: "whisper-1",
                httpHandler: { req in
                    box.append(req)
                    return (Data(#"{"error":{"message":"invalid api key"}}"#.utf8), httpResp(req.url!, status: 401))
                }
            )
            Issue.record("Expected asrFailed for HTTP 401")
        } catch DiaryAIError.asrFailed(let name, let status, _) {
            #expect(name == "自定义")
            #expect(status == 401)
            #expect(box.all.count == countBeforeFail + 1)
        }

        // 5) HTTP 200 without `text` field throws explicit parseFailed error
        do {
            _ = try await DiaryAI.transcribe(
                fileURL: wavURL, mode: .balanced, asrChoice: .custom, chatProvider: .custom,
                statusStore: statusStore, apiKeyLookup: { _ in "DUMMY_KEY" },
                customASRBaseURL: "https://relay.example.invalid", customASRModel: "whisper-1",
                httpHandler: { req in
                    return (Data(#"{"status":"ok"}"#.utf8), httpResp(req.url!, status: 200))
                }
            )
            Issue.record("Expected parseFailed when JSON lacks text")
        } catch DiaryAIError.parseFailed(let name, let msg) {
            #expect(name == "自定义")
            #expect(msg.contains("text"))
        }

        // 6) testASRConnection(.custom): keyword transcript -> success; empty text -> protocol warning; missing text -> failure
        let testOK = await DiaryAI.testASRConnection(
            provider: .custom,
            baseURLOverride: "https://relay.example.invalid",
            modelOverride: "whisper-1",
            apiKeyOverride: "DUMMY_KEY",
            timeout: 321,
            httpHandler: { req in
                box.append(req)
                return (Data(#"{"text":"正在测试语音转文字的音频"}"#.utf8), httpResp(req.url!, status: 200))
            }
        )
        #expect(testOK.success == true)
        #expect(testOK.message.contains("whisper-1"))
        #expect(testOK.transcript == "正在测试语音转文字的音频")
        #expect(box.all.last?.timeoutInterval == 321)

        let testEmpty = await DiaryAI.testASRConnection(
            provider: .custom,
            baseURLOverride: "https://relay.example.invalid",
            modelOverride: "whisper-1",
            apiKeyOverride: "DUMMY_KEY",
            timeout: 321,
            httpHandler: { req in
                box.append(req)
                return (Data(#"{"text":""}"#.utf8), httpResp(req.url!, status: 200))
            }
        )
        #expect(testEmpty.success == false)
        #expect(testEmpty.message.contains("whisper-1"))
        #expect(testEmpty.message.contains(DiaryAI.asrTestNoTextMessage))
        #expect(box.all.last?.timeoutInterval == 321)

        let testMissingText = await DiaryAI.testASRConnection(
            provider: .custom,
            baseURLOverride: "https://relay.example.invalid",
            modelOverride: "whisper-1",
            apiKeyOverride: "DUMMY_KEY",
            httpHandler: { req in
                return (Data(#"{}"#.utf8), httpResp(req.url!, status: 200))
            }
        )
        #expect(testMissingText.success == false)
        #expect(testMissingText.message.contains("text"))
    }

    // MARK: - Task 5: Group-buy coupon prompt & local fallback regression (db038c6)

    @Test func groupBuyCouponPromptAndLocalFallbackRegression() {
        let ref = shanghaiDate(2026, 12, 24, 12, 30)
        let prompt = AIParser.buildParseSystemPrompt(chat: false, referenceDate: ref)
        #expect(prompt.contains("团购券详情页"))
        #expect(prompt.contains("请在 YYYY.MM.DD 前使用"))
        #expect(prompt.contains("适用门店"))
        #expect(prompt.contains("划线原价"))
        #expect(prompt.contains("消费返"))

        // Fictional coupon detail page OCR: validity line sits directly above price,
        // includes strikethrough price & cashback noise, and must default to expense.
        let couponOCR = """
        待使用
        示例汉堡香辣套餐
        请在 2027.01.07 前使用
        ¥18.08
        划线 ¥32.00
        消费返 0.50 元
        适用门店 12 家
        券号 987654321
        随时退·过期自动退
        """
        let parsed = BillParser.parse(couponOCR, referenceDate: ref, userRules: [])
        #expect(parsed.type == .expense)
        #expect(parsed.amountCents == 1808)
        #expect(shanghaiYMD(parsed.date) == (2026, 12, 24))
        #expect(!parsed.merchant.contains("2027"))
        #expect(!parsed.merchant.contains("前使用"))
        #expect(!parsed.merchant.contains("有效期"))
        #expect(!parsed.merchant.contains("适用门店"))
        #expect(!parsed.merchant.contains("券号"))

        // Second fictional coupon sample with explicit future expiry datetime & cashback
        let coffeeOCR = """
        示例咖啡生椰拿铁
        有效期至 2027-03-15 23:59
        消费返 1.00 元
        ¥9.90
        门市价 ¥19.00
        赠送好友 去使用
        """
        let coffeeParsed = BillParser.parse(coffeeOCR, referenceDate: ref, userRules: [])
        #expect(coffeeParsed.type == .expense)
        #expect(coffeeParsed.amountCents == 990)
        #expect(shanghaiYMD(coffeeParsed.date) == (2026, 12, 24))
        #expect(!coffeeParsed.merchant.contains("有效期"))
        #expect(!coffeeParsed.merchant.contains("2027"))
        #expect(!coffeeParsed.merchant.contains("消费返"))
    }
}
