// Migrated from Tests/v061_main.swift to Swift Testing (P0-1, 2026-12-22).
// Assertions preserved verbatim; failure counter asserted at the end.
import Foundation
import Testing
@testable import Bookkeeping

struct V061Tests {
    @Test func v061ASR() async {
        // Synthetic self-test suite for v0.6.1 (build 16): Qwen qwen3-asr-flash ASR default,
        // one-time migration back from the prior DeepSeek-default build, explicit DeepSeek fallback
        // with reminders, DashScope/Bailian error classification, manual switching, and Qwen qwen4-max chat preservation.
        // Contains ONLY fictional data and placeholder tokens (zero personal info, zero real keys).
        // Compile on macOS alongside App sources (same way as Tests/v060_main.swift).

        var v061Failures = 0

        func expectV061(_ cond: @autoclosure () -> Bool, _ name: String) {
            if cond() {
                print("PASS \(name)")
            } else {
                print("FAIL \(name)")
                v061Failures += 1
            }
        }

        final class RecordedRequestsBox: @unchecked Sendable {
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

            func reset() {
                lock.lock()
                _requests.removeAll()
                lock.unlock()
            }
        }

        func makeTempWAV() -> URL {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("jiyibi-v061-test-\(UUID().uuidString.lowercased()).wav")
            // Minimal 44-byte RIFF/WAV header placeholder + 1600 bytes silence (16kHz mono 16-bit PCM).
            var data = Data(repeating: 0, count: 44 + 1600)
            data.replaceSubrange(0..<4, with: Data("RIFF".utf8))
            data.replaceSubrange(8..<12, with: Data("WAVE".utf8))
            try! data.write(to: url)
            return url
        }

        func httpResp(_ url: URL, status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        }

        func runSuite() async {
            let dsToken = "DUMMY_DS_TOKEN"
            let qwenToken = "DUMMY_QWEN_TOKEN"
            let wavURL = makeTempWAV()
            defer { try? FileManager.default.removeItem(at: wavURL) }

            // 1) Fresh install: default ASR = Qwen (qwen3-asr-flash)
            let freshSuite = "org.jiyibi.tests.v061.fresh.\(UUID().uuidString)"
            let freshDefaults = UserDefaults(suiteName: freshSuite)!
            defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
            expectV061(AIParser.readASRProvider(defaults: freshDefaults) == .qwen, "Fresh install defaults ASR to Qwen")
            expectV061(freshDefaults.bool(forKey: AIParser.asrDefaultQwenMigratedKey), "Qwen migration flag set after fresh read")
            expectV061(AIParser.defaultQwenASRModel == "qwen3-asr-flash", "Default Qwen ASR model is qwen3-asr-flash")

            // 2) Prior 0.6.1 DeepSeek-default flag + deepseek -> migrates back to Qwen once, clears stale fallback key,
            //    then manual switch to DeepSeek is preserved on subsequent migration checks
            let priorDSSuite = "org.jiyibi.tests.v061.priords.\(UUID().uuidString)"
            let priorDSDefaults = UserDefaults(suiteName: priorDSSuite)!
            defer { priorDSDefaults.removePersistentDomain(forName: priorDSSuite) }
            priorDSDefaults.set(true, forKey: AIParser.legacyASRDefaultDeepSeekMigratedKey)
            priorDSDefaults.set(ASRProvider.deepseek.rawValue, forKey: AIParser.asrProviderDefaultsKey)
            priorDSDefaults.set(ASRFallbackReason.quotaExhausted.rawValue, forKey: AIParser.legacyASRFallbackReasonKey)
            expectV061(AIParser.readASRProvider(defaults: priorDSDefaults) == .qwen, "Prior DeepSeek-default migration reverts to Qwen once")
            expectV061(priorDSDefaults.string(forKey: AIParser.legacyASRFallbackReasonKey) == nil, "Legacy DeepSeek-fallback state cleared on migration")
            priorDSDefaults.set(ASRProvider.deepseek.rawValue, forKey: AIParser.asrProviderDefaultsKey)
            AIParser.migrateASRDefaultIfNeeded(defaults: priorDSDefaults)
            expectV061(AIParser.readASRProvider(defaults: priorDSDefaults) == .deepseek, "Manual switch to DeepSeek preserved after re-migration")

            // 3) Prior 0.6.1 DeepSeek-default flag + manual follow_ai -> preserved
            let priorFollowSuite = "org.jiyibi.tests.v061.priorfollow.\(UUID().uuidString)"
            let priorFollowDefaults = UserDefaults(suiteName: priorFollowSuite)!
            defer { priorFollowDefaults.removePersistentDomain(forName: priorFollowSuite) }
            priorFollowDefaults.set(true, forKey: AIParser.legacyASRDefaultDeepSeekMigratedKey)
            priorFollowDefaults.set(ASRProvider.followAI.rawValue, forKey: AIParser.asrProviderDefaultsKey)
            expectV061(AIParser.readASRProvider(defaults: priorFollowDefaults) == .followAI, "Prior DeepSeek-default user who manually chose follow_ai stays follow_ai")

            // 4) Legacy v0.6.0 follow_ai (without prior DeepSeek migration flag) -> Qwen once, then manual switch preserved
            let v060FollowSuite = "org.jiyibi.tests.v061.v060follow.\(UUID().uuidString)"
            let v060FollowDefaults = UserDefaults(suiteName: v060FollowSuite)!
            defer { v060FollowDefaults.removePersistentDomain(forName: v060FollowSuite) }
            v060FollowDefaults.set(ASRProvider.followAI.rawValue, forKey: AIParser.asrProviderDefaultsKey)
            expectV061(AIParser.readASRProvider(defaults: v060FollowDefaults) == .qwen, "Legacy v0.6.0 follow_ai migrates to Qwen")
            v060FollowDefaults.set(ASRProvider.followAI.rawValue, forKey: AIParser.asrProviderDefaultsKey)
            AIParser.migrateASRDefaultIfNeeded(defaults: v060FollowDefaults)
            expectV061(AIParser.readASRProvider(defaults: v060FollowDefaults) == .followAI, "Manual switch back to follow_ai preserved after re-migration")

            // 5) Legacy v0.6.0 explicit deepseek (without prior DeepSeek migration flag) -> preserved
            let v060DSSuite = "org.jiyibi.tests.v061.v060ds.\(UUID().uuidString)"
            let v060DSDefaults = UserDefaults(suiteName: v060DSSuite)!
            defer { v060DSDefaults.removePersistentDomain(forName: v060DSSuite) }
            v060DSDefaults.set(ASRProvider.deepseek.rawValue, forKey: AIParser.asrProviderDefaultsKey)
            expectV061(AIParser.readASRProvider(defaults: v060DSDefaults) == .deepseek, "Legacy v0.6.0 explicit DeepSeek preserved")

            // 6) DashScope / Qwen error classification checks
            let qwen402 = Data("{\"error\":{\"message\":\"Insufficient Balance\"}}".utf8)
            let qwen403Arrearage = Data("{\"code\":\"Arrearage\",\"message\":\"Account overdue, please recharge\"}".utf8)
            let qwen429FreeTier = Data("{\"error\":{\"code\":\"AllocationQuota.FreeTierOnly\",\"message\":\"Free tier quota exhausted\"}}".utf8)
            let qwen429Quota = Data("{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"You exceeded your current quota\"}}".utf8)
            let qwen401 = Data("{\"error\":{\"code\":\"InvalidApiKey\",\"message\":\"Authentication Fails\"}}".utf8)
            let qwen403Auth = Data("{\"code\":\"InvalidApiKey\",\"message\":\"Invalid API-key provided\"}".utf8)
            let qwen429Rate = Data("{\"error\":{\"code\":\"Throttling.RateQuota\",\"message\":\"Rate limit reached for requests\"}}".utf8)
            let qwen500 = Data("{\"error\":{\"message\":\"Internal server error\"}}".utf8)
            let qwen400 = Data("{\"error\":{\"message\":\"Invalid audio format\"}}".utf8)
            expectV061(DiaryAI.classifyQwenASRFallback(status: 402, responseData: qwen402) == .quotaExhausted, "HTTP 402 classified as quotaExhausted")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 403, responseData: qwen403Arrearage) == .quotaExhausted, "HTTP 403 Arrearage classified as quotaExhausted")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 429, responseData: qwen429FreeTier) == .quotaExhausted, "HTTP 429 AllocationQuota.FreeTierOnly classified as quotaExhausted")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 429, responseData: qwen429Quota) == .quotaExhausted, "HTTP 429 insufficient_quota classified as quotaExhausted")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 401, responseData: qwen401) == .invalidKey, "HTTP 401 classified as invalidKey")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 403, responseData: qwen403Auth) == .invalidKey, "HTTP 403 InvalidApiKey classified as invalidKey")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 429, responseData: qwen429Rate) == nil, "Generic HTTP 429 rate limit does NOT trigger quota fallback")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 500, responseData: qwen500) == nil, "HTTP 500 does NOT trigger quota fallback")
            expectV061(DiaryAI.classifyQwenASRFallback(status: 400, responseData: qwen400) == nil, "HTTP 400 invalid audio does NOT trigger quota fallback")

            // Isolated status store
            let statusSuite = "org.jiyibi.tests.v061.status.\(UUID().uuidString)"
            let statusDefaults = UserDefaults(suiteName: statusSuite)!
            defer { statusDefaults.removePersistentDomain(forName: statusSuite) }
            let statusStore = ASRStatusStore(defaults: statusDefaults)
            let box = RecordedRequestsBox()
            let qwenOKBody = Data("{\"id\":\"q1\",\"choices\":[{\"message\":{\"content\":\"午饭二十块\"}}]}".utf8)
            let dsOKBody = Data("{\"request_id\":\"d1\",\"text\":\"咖啡十八块\",\"duration_ms\":1200}".utf8)

            // 7) Qwen Key missing + DS Key present -> DeepSeek fallback with reminder
            do {
                box.reset()
                let res = try await DiaryAI.transcribe(
                    fileURL: wavURL,
                    mode: .balanced,
                    asrChoice: .qwen,
                    chatProvider: .qwen,
                    statusStore: statusStore,
                    apiKeyLookup: { $0 == .deepseek ? dsToken : "" },
                    httpHandler: { req in
                        box.append(req)
                        return (dsOKBody, httpResp(req.url!, status: 200))
                    }
                )
                expectV061(res.provider == .deepseek && res.fallbackReason == .missingKey, "Missing Qwen key falls back to DeepSeek")
                expectV061(res.fallbackNotice?.contains("未填千问 Key") == true && res.fallbackNotice?.contains("已用 DeepSeek 兜底") == true, "Missing Qwen key notice reminds user")
                expectV061(statusStore.persistedFallbackReason == .missingKey, "Status store marks fallback active")
                expectV061(box.all.count == 1 && box.all[0].value(forHTTPHeaderField: "Authorization") == "Bearer \(dsToken)", "Only DeepSeek token sent to DeepSeek")
                expectV061(box.all[0].url?.path.hasSuffix("/v1/tools/asr") == true, "DeepSeek fallback hits /v1/tools/asr")
            } catch {
                expectV061(false, "Missing Qwen key with DS key threw unexpectedly: \(error)")
            }

            // 8) Qwen Key missing + DS Key missing -> clear error prompting Qwen Key
            do {
                _ = try await DiaryAI.transcribe(
                    fileURL: wavURL,
                    mode: .balanced,
                    asrChoice: .qwen,
                    chatProvider: .qwen,
                    statusStore: statusStore,
                    apiKeyLookup: { _ in "" },
                    httpHandler: { req in (Data(), httpResp(req.url!, status: 500)) }
                )
                expectV061(false, "Missing both keys should throw")
            } catch let err as DiaryAIError {
                if case .asrFallbackFailed(.missingKey, _) = err {
                    let desc = err.localizedDescription
                    expectV061(desc.contains("千问 Key") && desc.contains("设置"), "Missing both keys error tells user to fill Qwen Key")
                } else {
                    expectV061(false, "Unexpected DiaryAIError: \(err)")
                }
            } catch {
                expectV061(false, "Unexpected error: \(error)")
            }

            // 9) Qwen HTTP 402 -> DeepSeek fallback with exact banner text, twice in a row (never silenced)
            for attempt in 1...2 {
                do {
                    box.reset()
                    let res = try await DiaryAI.transcribe(
                        fileURL: wavURL,
                        mode: .balanced,
                        asrChoice: .qwen,
                        chatProvider: .qwen,
                        statusStore: statusStore,
                        apiKeyLookup: { $0 == .deepseek ? dsToken : qwenToken },
                        httpHandler: { req in
                            box.append(req)
                            if req.url?.host == "dashscope.aliyuncs.com" {
                                return (qwen402, httpResp(req.url!, status: 402))
                            }
                            return (dsOKBody, httpResp(req.url!, status: 200))
                        }
                    )
                    expectV061(res.fallbackNotice == "千问额度没了，已用 DeepSeek 兜底", "Attempt \(attempt) emits exact quota fallback notice")
                    expectV061(res.fallbackNotificationTitle == "千问额度没了" && res.fallbackNotificationBody?.contains("DeepSeek") == true, "Attempt \(attempt) emits fallback notification payload")
                    expectV061(statusStore.persistedFallbackReason == .quotaExhausted, "Attempt \(attempt) keeps fallback status")
                    expectV061(box.all.count == 2, "Attempt \(attempt) calls Qwen then DeepSeek")
                    expectV061(box.all[0].value(forHTTPHeaderField: "Authorization") == "Bearer \(qwenToken)", "Attempt \(attempt) Qwen request uses Qwen token only")
                    expectV061(box.all[1].value(forHTTPHeaderField: "Authorization") == "Bearer \(dsToken)", "Attempt \(attempt) DS request uses DS token only")
                } catch {
                    expectV061(false, "HTTP 402 attempt \(attempt) threw unexpectedly: \(error)")
                }
            }

            // 10) Qwen HTTP 401 -> invalidKey fallback to DeepSeek
            do {
                let res = try await DiaryAI.transcribe(
                    fileURL: wavURL,
                    mode: .balanced,
                    asrChoice: .qwen,
                    chatProvider: .qwen,
                    statusStore: statusStore,
                    apiKeyLookup: { $0 == .deepseek ? dsToken : qwenToken },
                    httpHandler: { req in
                        if req.url?.host == "dashscope.aliyuncs.com" {
                            return (qwen401, httpResp(req.url!, status: 401))
                        }
                        return (dsOKBody, httpResp(req.url!, status: 200))
                    }
                )
                expectV061(res.fallbackReason == .invalidKey && statusStore.persistedFallbackReason == .invalidKey, "HTTP 401 falls back to DeepSeek with invalidKey")
                expectV061(res.fallbackNotice?.contains("千问 Key 失效") == true && res.fallbackNotice?.contains("DeepSeek") == true, "HTTP 401 notice reminds user")
            } catch {
                expectV061(false, "HTTP 401 threw unexpectedly: \(error)")
            }

            // 11) Transient timeout does NOT fallback and does NOT misreport quota exhausted
            do {
                box.reset()
                _ = try await DiaryAI.transcribe(
                    fileURL: wavURL,
                    mode: .balanced,
                    asrChoice: .qwen,
                    chatProvider: .qwen,
                    statusStore: statusStore,
                    apiKeyLookup: { $0 == .deepseek ? dsToken : qwenToken },
                    httpHandler: { req in
                        box.append(req)
                        throw URLError(.timedOut)
                    }
                )
                expectV061(false, "Timeout should throw retryable error")
            } catch {
                let desc = error.localizedDescription
                expectV061(box.all.count == 1, "Timeout does NOT call DeepSeek fallback")
                expectV061(!desc.contains("额度没了"), "Timeout does NOT misreport quota exhausted")
            }

            // 12) Qwen recovers (HTTP 200) -> clears fallback state back to nil (默认千问)
            do {
                box.reset()
                let res = try await DiaryAI.transcribe(
                    fileURL: wavURL,
                    mode: .balanced,
                    asrChoice: .qwen,
                    chatProvider: .qwen,
                    statusStore: statusStore,
                    apiKeyLookup: { $0 == .deepseek ? dsToken : qwenToken },
                    httpHandler: { req in
                        box.append(req)
                        return (qwenOKBody, httpResp(req.url!, status: 200))
                    }
                )
                expectV061(res.provider == .qwen && res.fallbackReason == nil && res.fallbackNotice == nil, "Qwen recovery returns clean Qwen result")
                expectV061(statusStore.persistedFallbackReason == nil, "Qwen recovery clears fallback status")
                expectV061(box.all.count == 1 && box.all[0].url?.path.hasSuffix("/compatible-mode/v1/chat/completions") == true, "Qwen ASR hits /compatible-mode/v1/chat/completions")
            } catch {
                expectV061(false, "Qwen recovery threw unexpectedly: \(error)")
            }

            // 13) Manual DeepSeek selection skips Qwen directly with no fallback notice
            do {
                box.reset()
                let res = try await DiaryAI.transcribe(
                    fileURL: wavURL,
                    mode: .balanced,
                    asrChoice: .deepseek,
                    chatProvider: .qwen,
                    statusStore: statusStore,
                    apiKeyLookup: { $0 == .deepseek ? dsToken : qwenToken },
                    httpHandler: { req in
                        box.append(req)
                        return (dsOKBody, httpResp(req.url!, status: 200))
                    }
                )
                expectV061(res.provider == .deepseek && res.fallbackNotice == nil && box.all.count == 1, "Manual DeepSeek calls DeepSeek directly without fallback notice")
                expectV061(box.all[0].url?.path.hasSuffix("/v1/tools/asr") == true, "Manual DeepSeek hits /v1/tools/asr")
            } catch {
                expectV061(false, "Manual DeepSeek threw unexpectedly: \(error)")
            }

            // 14) Chat remains Qwen qwen4-max and ASR defaults to Qwen qwen3-asr-flash
            expectV061(AIProvider.qwen.defaultModel == "qwen4-max", "Qwen chat default model remains qwen4-max")
            expectV061(AIParser.effectiveASRProvider(asrChoice: .qwen, chatProvider: .deepseek) == .qwen, "Chat=DeepSeek & ASR=Qwen stay decoupled")
            expectV061(AIParser.resolveChatURL(for: .qwen)?.host == "dashscope.aliyuncs.com", "Qwen chat endpoint unchanged")
            expectV061(AIParser.resolveASRURL()?.path.hasSuffix("/v1/tools/asr") == true, "DeepSeek fallback endpoint uses /v1/tools/asr")
            expectV061(AIParser.resolveQwenASRURL()?.path.hasSuffix("/compatible-mode/v1/chat/completions") == true, "Qwen ASR endpoint uses /compatible-mode/v1/chat/completions")
        }
        await runSuite()
        #expect(v061Failures == 0)
    }
}
