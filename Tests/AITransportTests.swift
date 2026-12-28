// P1-3 unified AI transport (2026-12-22): payload/header/timeout equivalence
// with the previous hand-built requests, reply decoding (incl. DeepSeek
// reasoning_content), server-error extraction, and error mapping through a
// fake handler. Fictional endpoints/keys only; no network is touched.
import Foundation
import Testing
@testable import Bookkeeping

struct AITransportTests {
    private let url = URL(string: "https://example.invalid/chat/completions")!

    private func payload(of req: URLRequest) throws -> [String: Any] {
        let body = try #require(req.httpBody)
        return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @Test func chatRequestMatchesLegacyPayload() throws {
        let req = try AITransport.chatRequest(
            url: url,
            apiKey: "test-key",
            options: AIChatOptions(
                model: "qwen4-max",
                messages: [.system("sys"), .user("hello")],
                temperature: 0,
                jsonObjectResponse: true,
                timeout: 12
            )
        )
        #expect(req.httpMethod == "POST")
        #expect(req.timeoutInterval == 12)
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        let body = try payload(of: req)
        #expect(body["model"] as? String == "qwen4-max")
        #expect((body["temperature"] as? NSNumber)?.doubleValue == 0)
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "json_object")
        #expect(body["max_tokens"] == nil)
        // App chat calls keep model default thinking (do not send enable_thinking=false).
        #expect(body["chat_template_kwargs"] == nil)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect(messages[0]["content"] as? String == "sys")
        #expect(messages[1]["role"] as? String == "user")
        #expect(messages[1]["content"] as? String == "hello")
    }

    @Test func reasonerOmitsTemperatureAndResponseFormat() throws {
        // DeepSeek reasoner path: no temperature, no response_format,
        // max_tokens present (connection-test shape).
        let req = try AITransport.chatRequest(
            url: url,
            apiKey: "test-key",
            options: AIChatOptions(
                model: "deepseek-reasoner",
                messages: [.user("Reply with OK")],
                maxTokens: 128,
                timeout: 30
            )
        )
        #expect(req.timeoutInterval == 30)
        let body = try payload(of: req)
        #expect(body["temperature"] == nil)
        #expect(body["response_format"] == nil)
        #expect((body["max_tokens"] as? NSNumber)?.intValue == 128)
        #expect(body["chat_template_kwargs"] == nil)
    }

    @Test func modelsRequestIsGETWithAccept() {
        let req = AITransport.modelsRequest(
            url: URL(string: "https://example.invalid/models")!,
            apiKey: "test-key",
            timeout: 15
        )
        #expect(req.httpMethod == "GET")
        #expect(req.timeoutInterval == 15)
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(req.httpBody == nil)
    }

    @Test func decodeChatReplyContentAndReasoning() throws {
        let data = Data(#"{"choices":[{"message":{"content":"OK","reasoning_content":"thinking"}}]}"#.utf8)
        let reply = try #require(AITransport.decodeChatReply(from: data))
        #expect(reply.content == "OK")
        #expect(reply.reasoningContent == "thinking")

        let nullContent = Data(#"{"choices":[{"message":{"content":null,"reasoning_content":"only reasoning"}}]}"#.utf8)
        let reply2 = try #require(AITransport.decodeChatReply(from: nullContent))
        #expect(reply2.content == nil)
        #expect(reply2.reasoningContent == "only reasoning")

        #expect(AITransport.decodeChatReply(from: Data(#"{"choices":[]}"#.utf8)) == nil)
        #expect(AITransport.decodeChatReply(from: Data("not json".utf8)) == nil)
    }

    @Test func serverErrorDetailVariants() {
        #expect(AITransport.serverErrorDetail(from: Data(#"{"error":{"message":"bad key"}}"#.utf8)) == "bad key")
        #expect(AITransport.serverErrorDetail(from: Data(#"{"error":"oops"}"#.utf8)) == "oops")
        #expect(AITransport.serverErrorDetail(from: Data(#"{"message":"quota"}"#.utf8)) == "quota")
        #expect(AITransport.serverErrorDetail(from: Data("plain failure".utf8)) == "plain failure")
        // AIParser keeps delegating to the same implementation.
        #expect(AIParser.extractServerError(from: Data(#"{"error":{"message":"bad key"}}"#.utf8)) == "bad key")
    }

    private func fakeHandler(status: Int, body: String) -> AITransport.Handler {
        { req in
            let response = HTTPURLResponse(
                url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil
            )!
            return (Data(body.utf8), response)
        }
    }

    @Test func sendChatMapsHTTPTransportAndInvalid() async throws {
        let options = AIChatOptions(model: "m", messages: [.user("hi")], timeout: 5)

        let reply = try await AITransport.sendChat(
            url: url, apiKey: "k", options: options,
            handler: fakeHandler(status: 200, body: #"{"choices":[{"message":{"content":"done"}}]}"#)
        )
        #expect(reply.content == "done")

        do {
            _ = try await AITransport.sendChat(
                url: url, apiKey: "k", options: options,
                handler: fakeHandler(status: 401, body: #"{"error":{"message":"invalid key"}}"#)
            )
            Issue.record("expected http error")
        } catch AITransportError.http(let status, let detail) {
            #expect(status == 401)
            #expect(detail == "invalid key")
        }

        do {
            _ = try await AITransport.sendChat(
                url: url, apiKey: "k", options: options,
                handler: fakeHandler(status: 200, body: #"{"nope":true}"#)
            )
            Issue.record("expected invalidResponse")
        } catch AITransportError.invalidResponse {
            // expected
        }

        struct Boom: LocalizedError { var errorDescription: String? { "network down" } }
        do {
            _ = try await AITransport.sendChat(
                url: url, apiKey: "k", options: options,
                handler: { _ in throw Boom() }
            )
            Issue.record("expected transport error")
        } catch AITransportError.transport(let detail) {
            #expect(detail == "network down")
        }
    }

    @Test func sendGETReturnsBodyAndMapsHTTP() async throws {
        let data = try await AITransport.sendGET(
            url: url, apiKey: "k", timeout: 5,
            handler: fakeHandler(status: 200, body: #"{"data":[{"id":"m1"}]}"#)
        )
        #expect(String(data: data, encoding: .utf8)?.contains("m1") == true)

        do {
            _ = try await AITransport.sendGET(
                url: url, apiKey: "k", timeout: 5,
                handler: fakeHandler(status: 500, body: "server boom")
            )
            Issue.record("expected http error")
        } catch AITransportError.http(let status, let detail) {
            #expect(status == 500)
            #expect(detail == "server boom")
        }
    }
}

private final class DirectASRURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"choices":[{"message":{"content":[{"type":"text","text":"合成转写"}]}}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

struct DirectASRTests {
    @Test func legacyProtocolDefaultsAndIndependentPreference() throws {
        let name = "DirectASRTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(AIParser.customASRProtocol(defaults: defaults) == .multipart)
        defaults.set("unknown", forKey: AIParser.customASRProtocolDefaultsKey)
        #expect(AIParser.customASRProtocol(defaults: defaults) == .multipart)
        defaults.set(AIParser.legacyQwenChatCompletionsProtocolRawValue, forKey: AIParser.customASRProtocolDefaultsKey)
        #expect(AIParser.customASRProtocol(defaults: defaults) == .chatCompletions)
        #expect(defaults.string(forKey: AIParser.customASRProtocolDefaultsKey) == CustomASRProtocol.chatCompletions.rawValue)
        AIParser.setCustomASRProtocol(.multipart, defaults: defaults)
        #expect(AIParser.customASRProtocol(defaults: defaults) == .multipart)
        AIParser.setCustomASRProtocol(.chatCompletions, defaults: defaults)
        #expect(AIParser.customASRProtocol(defaults: defaults) == .chatCompletions)
        #expect(ASRProvider.allCases == [.followAI, .deepseek, .qwen, .custom])
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://asr.example.invalid", protocolKind: .chatCompletions)?.absoluteString == "https://asr.example.invalid/v1/chat/completions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://asr.example.invalid/openai/v1/", protocolKind: .chatCompletions)?.absoluteString == "https://asr.example.invalid/openai/v1/chat/completions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://asr.example.invalid/v1/chat/completions/", protocolKind: .chatCompletions)?.absoluteString == "https://asr.example.invalid/v1/chat/completions")
        #expect(AIParser.resolveCustomASRURL(baseURLOverride: "https://asr.example.invalid/v1/audio/transcriptions", protocolKind: .chatCompletions) == nil)
    }

    @Test func customChatConnectsDirectlyWithOnlyASRCredentials() async throws {
        let wav = DiaryAI.makeSilentWAVData(durationSeconds: 1, sampleRate: 16000)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("direct-asr-\(UUID()).wav")
        try wav.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DirectASRURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let result = try await DiaryAI.transcribe(
            fileURL: file, mode: .balanced, asrChoice: .custom, chatProvider: .deepseek,
            apiKeyLookup: { $0 == .custom ? "synthetic-asr-key" : "synthetic-chat-key" },
            customASRBaseURL: "https://audio.example.invalid", customASRModel: "audio-capable-model",
            customASRProtocol: .chatCompletions, timeout: 19,
            httpHandler: { request in
                #expect(request.url?.absoluteString == "https://audio.example.invalid/v1/chat/completions")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-asr-key")
                #expect(request.timeoutInterval == 19)
                let body = try #require(request.httpBody)
                let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(object["model"] as? String == "audio-capable-model")
                #expect(object["asr_options"] == nil)
                #expect(object["enable_thinking"] == nil)
                #expect(object["temperature"] == nil)
                let messages = try #require(object["messages"] as? [[String: Any]])
                let content = try #require(messages.first?["content"] as? [[String: Any]])
                #expect(content.count == 2)
                #expect(content.first?["type"] as? String == "text")
                let audio = try #require(content.last?["input_audio"] as? [String: Any])
                #expect(audio["format"] as? String == "wav")
                #expect(audio["data"] as? String == wav.base64EncodedString())
                return try await session.data(for: request)
            }
        )
        #expect(result.text == "合成转写")
        #expect(result.provider == .custom)
        #expect(result.durationMs == 0)
        #expect(result.fallbackReason == nil)
    }

    @Test func legacyQwenOmniProtocolMigratesToChatCompletions() throws {
        let name = "DirectASRTests-migration-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("qwen_chat_completions", forKey: AIParser.customASRProtocolDefaultsKey)
        let migrated = AIParser.migrateCustomASRProtocolIfNeeded(defaults: defaults)
        #expect(migrated == .chatCompletions)
        #expect(defaults.string(forKey: AIParser.customASRProtocolDefaultsKey) == CustomASRProtocol.chatCompletions.rawValue)
        #expect(AIParser.customASRProtocol(defaults: defaults) == .chatCompletions)
        #expect(CustomASRProtocol.allCases == [.multipart, .chatCompletions])
    }

    @Test(arguments: [401, 429, 500, 400])
    func customChatHTTPFailureNeverReplaysToAnotherProvider(status: Int) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("direct-asr-error-\(UUID()).wav")
        try DiaryAI.makeSilentWAVData().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let count = ASRRequestCount()
        do {
            _ = try await DiaryAI.transcribe(
                fileURL: file, mode: .balanced, asrChoice: .custom, chatProvider: .qwen,
                apiKeyLookup: { _ in "synthetic-key" },
                customASRBaseURL: "https://audio.example.invalid", customASRModel: "audio-model",
                customASRProtocol: .chatCompletions,
                httpHandler: { request in
                    await count.increment()
                    #expect(request.url?.host == "audio.example.invalid")
                    return (Data(#"{"error":{"message":"synthetic failure"}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            )
            Issue.record("Expected custom ASR failure")
        } catch DiaryAIError.asrFailed(_, let code, _) {
            #expect(code == status)
        }
        #expect(await count.value == 1)
    }

    @Test func chatTestRejectsMissingContentAndEmptyTranscriptAndRecommendsProtocol() async {
        let missing = await DiaryAI.testASRConnection(
            provider: .custom, baseURLOverride: "https://audio.example.invalid", modelOverride: "audio-model",
            apiKeyOverride: "synthetic-key", customASRProtocol: .chatCompletions,
            httpHandler: { request in
                (Data(#"{"text":"wrong protocol"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(!missing.success)
        let empty = await DiaryAI.testASRConnection(
            provider: .custom, baseURLOverride: "https://audio.example.invalid", modelOverride: "audio-model",
            apiKeyOverride: "synthetic-key", customASRProtocol: .chatCompletions,
            httpHandler: { request in
                (Data(#"{"choices":[{"message":{"content":""}}]}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(!empty.success)
        #expect(empty.message.contains(DiaryAI.asrTestNoTextMessage))

        let matched = await DiaryAI.testASRConnection(
            provider: .custom, baseURLOverride: "https://audio.example.invalid", modelOverride: "gemini-2.5-flash",
            apiKeyOverride: "synthetic-key", customASRProtocol: .chatCompletions,
            httpHandler: { request in
                (Data(#"{"choices":[{"message":{"content":"正在测试语音转文字"}}]}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(matched.success)
        #expect(matched.transcript == "正在测试语音转文字")

        #expect(CustomASRProtocol.recommended(forModel: "qwen3.8-omni-flash") == nil)
        #expect(CustomASRProtocol.recommended(forModel: "qwen3-omni-flash") == nil)
        #expect(CustomASRProtocol.recommended(forModel: "Gemini-2.5-Flash")?.protocolKind == .chatCompletions)
        #expect(CustomASRProtocol.recommended(forModel: "whisper-1") == nil)
        #expect(CustomASRProtocol.allCases == [.multipart, .chatCompletions])
        #expect(CustomASRProtocol.multipart.title == "官方转写接口")
        #expect(CustomASRProtocol.chatCompletions.title == "聊天模型转写")
    }
}

private actor ASRRequestCount {
    private(set) var value = 0
    func increment() { value += 1 }
}

struct CustomASRValidationTests {
    private var configuration: CustomASRConfiguration {
        CustomASRConfiguration(baseURL: "https://audio.example.invalid/v1", model: "synthetic-audio", apiKey: "synthetic-key", protocolKind: .chatCompletions)
    }

    @Test func savedConfigurationRemainsUsableWithoutUpgradeRetest() {
        let gate = CustomASRValidationGate(saved: configuration)
        #expect(gate.canEnableSaved)
        #expect(!gate.canSave)
        #expect(!CustomASRValidationGate().canEnableSaved)
    }

    @Test func everyDraftFieldInvalidatesSuccessfulTest() {
        var changes = [configuration, configuration, configuration, configuration]
        changes[0].baseURL = "https://other.example.invalid/v1"
        changes[1].model = "other-audio"
        changes[2].apiKey = "other-synthetic-key"
        changes[3].protocolKind = .multipart
        for changed in changes {
            var gate = CustomASRValidationGate(saved: configuration)
            let ticket = gate.beginTest()
            let completed = gate.completeTest(ticket, success: true)
            #expect(completed)
            #expect(gate.canSave)
            gate.edit(changed)
            #expect(!gate.canSave)
            #expect(!gate.canEnableSaved)
        }
    }

    @Test func lateTestCannotValidateAnEditedThenRestoredDraft() {
        var gate = CustomASRValidationGate(saved: configuration)
        let oldTicket = gate.beginTest()
        var changed = configuration
        changed.model = "changed"
        gate.edit(changed)
        gate.edit(configuration)
        let acceptedRestoredDraft = gate.completeTest(oldTicket, success: true)
        #expect(!acceptedRestoredDraft)
        #expect(!gate.canSave)
        let newerTicket = gate.beginTest()
        let acceptedOldTicket = gate.completeTest(oldTicket, success: true)
        let acceptedNewerTicket = gate.completeTest(newerTicket, success: true)
        #expect(!acceptedOldTicket)
        #expect(acceptedNewerTicket)
        #expect(gate.canSave)
    }

    @Test func failedRetestRevokesPreviousSuccess() {
        var gate = CustomASRValidationGate(saved: configuration)
        let first = gate.beginTest()
        let completedFirst = gate.completeTest(first, success: true)
        #expect(completedFirst)
        let failed = gate.beginTest()
        #expect(!gate.canSave)
        let completedRetest = gate.completeTest(failed, success: false)
        #expect(completedRetest)
        #expect(!gate.canSave)
        #expect(gate.canEnableSaved)
    }

    @Test func savingRequiresSuccessfulCurrentTestAndPreservesSettingsWhenKeychainFails() {
        let name = "ASR-save-failure-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("https://old.example.invalid/v1", forKey: AIParser.customASRBaseURLDefaultsKey)
        defaults.set("old-model", forKey: AIParser.customASRModelDefaultsKey)
        defaults.set(CustomASRProtocol.multipart.rawValue, forKey: AIParser.customASRProtocolDefaultsKey)
        defaults.set(ASRProvider.qwen.rawValue, forKey: AIParser.asrProviderDefaultsKey)
        var writes = 0
        var gate = CustomASRValidationGate()
        gate.edit(configuration)
        #expect(!AIParser.saveValidatedCustomASRConfiguration(gate, defaults: defaults, keychainSet: { _, _ in writes += 1; return false }, keychainGet: { _ in "old-synthetic-key" }))
        #expect(writes == 0)
        let ticket = gate.beginTest()
        let completed = gate.completeTest(ticket, success: true)
        #expect(completed)
        #expect(!AIParser.saveValidatedCustomASRConfiguration(gate, defaults: defaults, keychainSet: { _, _ in writes += 1; return false }, keychainGet: { _ in "old-synthetic-key" }))
        #expect(writes == 1)
        #expect(defaults.string(forKey: AIParser.customASRBaseURLDefaultsKey) == "https://old.example.invalid/v1")
        #expect(defaults.string(forKey: AIParser.customASRModelDefaultsKey) == "old-model")
        #expect(defaults.string(forKey: AIParser.customASRProtocolDefaultsKey) == CustomASRProtocol.multipart.rawValue)
        #expect(defaults.string(forKey: AIParser.asrProviderDefaultsKey) == ASRProvider.qwen.rawValue)
    }

    @Test func successfulSaveCommitsAllASRFieldsAndLeavesChatProviderUsable() {
        let name = "ASR-save-success-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(AIProvider.custom.rawValue, forKey: AIParser.providerDefaultsKey)
        var storedKey = "old-synthetic-key"
        var gate = CustomASRValidationGate()
        gate.edit(configuration)
        let ticket = gate.beginTest()
        let completed = gate.completeTest(ticket, success: true)
        #expect(completed)
        #expect(AIParser.saveValidatedCustomASRConfiguration(gate, selection: .followAI, defaults: defaults, keychainSet: { value, _ in storedKey = value; return true }, keychainGet: { _ in storedKey }))
        gate.didSave()
        #expect(gate.canEnableSaved)
        #expect(defaults.string(forKey: AIParser.customASRBaseURLDefaultsKey) == configuration.baseURL)
        #expect(defaults.string(forKey: AIParser.customASRModelDefaultsKey) == configuration.model)
        #expect(defaults.string(forKey: AIParser.customASRProtocolDefaultsKey) == configuration.protocolKind.rawValue)
        #expect(defaults.string(forKey: AIParser.asrProviderDefaultsKey) == ASRProvider.followAI.rawValue)
        #expect(defaults.string(forKey: AIParser.providerDefaultsKey) == AIProvider.custom.rawValue)
    }

    @Test func rejectingAudioPreventsSavingAndEnabling() async {
        var gate = CustomASRValidationGate()
        gate.edit(configuration)
        let ticket = gate.beginTest()
        let response = await DiaryAI.testASRConnection(
            provider: .custom, baseURLOverride: configuration.baseURL, modelOverride: configuration.model,
            apiKeyOverride: configuration.apiKey, customASRProtocol: configuration.protocolKind,
            httpHandler: { request in
                (Data(#"{"error":{"message":"audio input is unsupported"}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(!response.success)
        let completed = gate.completeTest(ticket, success: response.success)
        #expect(completed)
        #expect(!gate.canSave)
        #expect(!gate.canEnableSaved)
    }

    @Test func chattyRefusalReplyPreventsSavingAndEnabling() async {
        var gate = CustomASRValidationGate()
        gate.edit(configuration)
        let ticket = gate.beginTest()
        let response = await DiaryAI.testASRConnection(
            provider: .custom, baseURLOverride: configuration.baseURL, modelOverride: "qwen3.8-omni-flash",
            apiKeyOverride: configuration.apiKey, customASRProtocol: configuration.protocolKind,
            httpHandler: { request in
                let payload = #"{"choices":[{"message":{"content":"没看到音频文件，我无法处理语音转文字测试，请重新上传。hs888t"}}]}"#
                return (Data(payload.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(!response.success)
        #expect(response.message.contains("协议选错"))
        #expect(response.message.contains("不支持音频"))
        let completed = gate.completeTest(ticket, success: response.success)
        #expect(completed)
        #expect(!gate.canSave)
        #expect(!gate.canEnableSaved)
    }
}
