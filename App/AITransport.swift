import Foundation

/// P1-3 unified AI transport (2026-12-22).
///
/// All OpenAI-compatible Chat Completions and `/models` traffic goes through
/// this thin layer; callers keep provider policy (which provider/key/baseURL,
/// prompts, temperature/response_format choices, timeouts, fallback rules and
/// user-facing error wording). Qwen ASR (`input_audio` + `asr_options`) and
/// DeepSeek ASR (multipart `/v1/tools/asr`) stay as provider adapters in
/// `DiaryAI` because their payloads are not plain Chat Completions.
///
/// MacPaw/OpenAI pilot evaluation (2026-12-22, see P0/P1 state file): the SDK
/// supports custom host/basePath and relaxed parsing, but it has no
/// `reasoning_content` (DeepSeek reasoner connection test relies on it),
/// splits the user-editable baseURL into host/port/scheme/basePath (current
/// settings accept a full `.../chat/completions` URL and http endpoints),
/// uses config-level timeouts (callers vary 12–45s per call), and replaces
/// the exact status/detail error strings the UI shows. Without real
/// DeepSeek/Qwen samples to validate against (keys stay in the user's Keychain,
/// shadow double-runs would double cost and re-send bill/diary text), the
/// pilot does not pass the P1 gate, so the URLSession transport stays behind
/// this interface as the single replacement point for a future SDK swap.
enum AITransportError: Error {
    /// Non-200 HTTP response; `detail` is the extracted server message.
    case http(status: Int, detail: String)
    /// URLSession-level failure; carries `error.localizedDescription`.
    case transport(String)
    /// HTTP 200 but no decodable choice/message in the body.
    case invalidResponse
    /// Request body could not be serialized (practically unreachable).
    case requestBuildFailed
}

enum AIChatContentPart: Sendable, Equatable {
    case text(String)
    case imageURL(url: String, detail: String? = nil)
}

struct AIChatMessage: Sendable {
    var role: String
    var content: String
    var parts: [AIChatContentPart]? = nil

    static func system(_ content: String) -> AIChatMessage { AIChatMessage(role: "system", content: content) }
    static func user(_ content: String) -> AIChatMessage { AIChatMessage(role: "user", content: content) }
    static func user(parts: [AIChatContentPart]) -> AIChatMessage {
        AIChatMessage(role: "user", content: "", parts: parts)
    }
    static func userImage(
        text: String,
        data: Data,
        mimeType: String = "image/jpeg",
        detail: String? = nil
    ) -> AIChatMessage {
        let base64 = data.base64EncodedString()
        return user(parts: [
            .text(text),
            .imageURL(url: "data:\(mimeType);base64,\(base64)", detail: detail)
        ])
    }
}

/// Per-call chat options. `nil` temperature/maxTokens omit the field entirely,
/// matching the previous hand-built payloads (e.g. reasoner models must not
/// receive `temperature`).
struct AIChatOptions: Sendable {
    var model: String
    var messages: [AIChatMessage]
    var temperature: Double? = nil
    var jsonObjectResponse: Bool = false
    var maxTokens: Int? = nil
    var timeout: TimeInterval
}

struct AIChatReply: Sendable {
    var content: String?
    var reasoningContent: String?
}

/// Detailed error metadata returned by `AITransport.sendChatDetailed` without
/// altering existing `AITransportError` cases used by tests and callers.
struct AITransportCallError: Error, Sendable {
    var transportError: AITransportError
    var httpStatus: Int?
    var errorDomain: String?
    var errorCode: Int?
}

private final class URLSessionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func store(_ task: URLSessionDataTask) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}

enum AITransport {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let live: Handler = { try await URLSession.shared.data(for: $0) }

    /// Task-level cancellable URLSession handler: cancelling the enclosing Swift Task
    /// immediately calls `URLSessionDataTask.cancel()`.
    static let liveCancellable: Handler = { request in
        let box = URLSessionTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = URLSession.shared.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                box.store(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: - Request construction

    static func chatRequest(url: URL, apiKey: String, options: AIChatOptions) throws -> URLRequest {
        let serializedMessages: [[String: Any]] = options.messages.map { msg in
            if let parts = msg.parts {
                let partObjects: [[String: Any]] = parts.map { part in
                    switch part {
                    case .text(let text):
                        return ["type": "text", "text": text]
                    case .imageURL(let imageURL, let detail):
                        var imgObj: [String: Any] = ["url": imageURL]
                        if let detail, !detail.isEmpty {
                            imgObj["detail"] = detail
                        }
                        return ["type": "image_url", "image_url": imgObj]
                    }
                }
                return ["role": msg.role, "content": partObjects]
            }
            return ["role": msg.role, "content": msg.content]
        }
        var payload: [String: Any] = [
            "model": options.model,
            "messages": serializedMessages,
        ]
        if let temperature = options.temperature {
            payload["temperature"] = temperature
        }
        if options.jsonObjectResponse {
            payload["response_format"] = ["type": "json_object"]
        }
        if let maxTokens = options.maxTokens {
            payload["max_tokens"] = maxTokens
        }

        var req = URLRequest(url: url, timeoutInterval: options.timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        } catch {
            throw AITransportError.requestBuildFailed
        }
        return req
    }

    static func modelsRequest(url: URL, apiKey: String, timeout: TimeInterval) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return req
    }

    // MARK: - Sending

    /// Sends one Chat Completions request and returns the first choice's
    /// message. Throws `AITransportError`; callers map it to their existing
    /// user-facing wording.
    static func sendChat(
        url: URL,
        apiKey: String,
        options: AIChatOptions,
        handler: Handler = live
    ) async throws -> AIChatReply {
        let req = try chatRequest(url: url, apiKey: apiKey, options: options)
        let data = try await send(req, handler: handler)
        guard let reply = decodeChatReply(from: data) else {
            throw AITransportError.invalidResponse
        }
        return reply
    }

    /// Sends one Chat Completions request with optional hard wall-clock deadline.
    /// Uses `withThrowingTaskGroup` + `Task.sleep` so both the child task and
    /// underlying `URLSessionDataTask` (via `liveCancellable`) are cancelled promptly
    /// rather than relying solely on `URLRequest.timeoutInterval`.
    static func sendChatDetailed(
        url: URL,
        apiKey: String,
        options: AIChatOptions,
        wallClockDeadline: TimeInterval? = nil,
        handler: @escaping Handler = liveCancellable
    ) async throws -> AIChatReply {
        let req: URLRequest
        do {
            req = try chatRequest(url: url, apiKey: apiKey, options: options)
        } catch let err as AITransportError {
            throw AITransportCallError(transportError: err, httpStatus: nil, errorDomain: "AITransport", errorCode: -2)
        } catch {
            let ns = error as NSError
            throw AITransportCallError(transportError: .requestBuildFailed, httpStatus: nil, errorDomain: ns.domain, errorCode: ns.code)
        }

        let data: Data
        let response: URLResponse
        do {
            if let wallClockDeadline {
                let clamped = max(0.05, wallClockDeadline)
                let nanos = UInt64((clamped * 1_000_000_000).rounded())
                (data, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                    group.addTask {
                        try await handler(req)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: nanos)
                        throw URLError(.timedOut)
                    }
                    defer { group.cancelAll() }
                    guard let first = try await group.next() else {
                        throw CancellationError()
                    }
                    return first
                }
            } else {
                (data, response) = try await handler(req)
            }
        } catch {
            let ns = error as NSError
            throw AITransportCallError(
                transportError: .transport(error.localizedDescription),
                httpStatus: nil,
                errorDomain: ns.domain,
                errorCode: ns.code
            )
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = serverErrorDetail(from: data)
            throw AITransportCallError(
                transportError: .http(status: status, detail: detail),
                httpStatus: status,
                errorDomain: "HTTP",
                errorCode: status
            )
        }
        guard let reply = decodeChatReply(from: data) else {
            throw AITransportCallError(
                transportError: .invalidResponse,
                httpStatus: status,
                errorDomain: "AITransport",
                errorCode: -1
            )
        }
        return reply
    }

    /// Sends a GET (model list) and returns the raw 200 body.
    static func sendGET(
        url: URL,
        apiKey: String,
        timeout: TimeInterval,
        handler: Handler = live
    ) async throws -> Data {
        try await send(modelsRequest(url: url, apiKey: apiKey, timeout: timeout), handler: handler)
    }

    private static func send(_ req: URLRequest, handler: Handler) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await handler(req)
        } catch {
            throw AITransportError.transport(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw AITransportError.http(status: status, detail: serverErrorDetail(from: data))
        }
        return data
    }

    // MARK: - Response decoding

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Msg: Decodable {
                var content: String?
                var reasoning_content: String?
            }
            var message: Msg
        }
        var choices: [Choice]
    }

    /// `nil` when the body has no decodable choices; a choice with null
    /// content yields a reply whose `content` is `nil` (callers decide
    /// whether that is "empty" or "parse failed", as before).
    static func decodeChatReply(from data: Data) -> AIChatReply? {
        guard let decoded = try? JSONDecoder().decode(ChatResponse.self, from: data),
              let first = decoded.choices.first else {
            return nil
        }
        return AIChatReply(content: first.message.content, reasoningContent: first.message.reasoning_content)
    }

    /// Extracts a human-readable server error message. Moved verbatim from
    /// `AIParser.extractServerError`; never logs or returns request content.
    static func serverErrorDetail(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
                return msg
            }
            if let msg = obj["error"] as? String { return msg }
            if let msg = obj["message"] as? String { return msg }
        }
        return String(data: data.prefix(200), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
