import Foundation
import CryptoKit

// MARK: - Aliyun OSS Configuration (NO real keys in source; user fills in App Settings)

struct DiaryOSSConfig: Equatable, Sendable {
    static let defaultEndpoint = ""
    static let defaultBucket = ""
    static let defaultPrefix = ""

    static let endpointDefaultsKey = "diaryOSSEndpoint"
    static let bucketDefaultsKey = "diaryOSSBucket"
    static let prefixDefaultsKey = "diaryOSSPrefix"
    static let accessKeyIdKeychainKey = "diaryOSSAccessKeyId"
    static let accessKeySecretKeychainKey = "diaryOSSAccessKeySecret"

    var endpoint: String
    var bucket: String
    var prefix: String
    var accessKeyId: String
    var accessKeySecret: String

    var normalizedEndpointHost: String {
        var host = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.lowercased().hasPrefix("https://") {
            host = String(host.dropFirst(8))
        } else if host.lowercased().hasPrefix("http://") {
            host = String(host.dropFirst(7))
        }
        if let slash = host.firstIndex(of: "/") {
            host = String(host[..<slash])
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: ". /"))
        let b = normalizedBucket
        if !b.isEmpty && host.lowercased().hasPrefix(b.lowercased() + ".") {
            host = String(host.dropFirst(b.count + 1))
        }
        return host
    }

    var normalizedBucket: String {
        bucket.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var normalizedPrefix: String {
        prefix
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .joined(separator: "/")
    }

    var trimmedAccessKeyId: String {
        accessKeyId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedAccessKeySecret: String {
        accessKeySecret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isConfigured: Bool {
        !normalizedEndpointHost.isEmpty
            && !normalizedBucket.isEmpty
            && !trimmedAccessKeyId.isEmpty
            && !trimmedAccessKeySecret.isEmpty
    }

    static func loadCurrent() -> DiaryOSSConfig {
        let defaults = UserDefaults.standard
        return DiaryOSSConfig(
            endpoint: defaults.string(forKey: endpointDefaultsKey) ?? defaultEndpoint,
            bucket: defaults.string(forKey: bucketDefaultsKey) ?? defaultBucket,
            prefix: defaults.string(forKey: prefixDefaultsKey) ?? defaultPrefix,
            accessKeyId: Keychain.get(accessKeyIdKeychainKey),
            accessKeySecret: Keychain.get(accessKeySecretKeychainKey)
        )
    }

    static func save(
        endpoint: String,
        bucket: String,
        prefix: String,
        accessKeyId: String,
        accessKeySecret: String
    ) -> Bool {
        UserDefaults.standard.set(endpoint.trimmingCharacters(in: .whitespacesAndNewlines), forKey: endpointDefaultsKey)
        UserDefaults.standard.set(bucket.trimmingCharacters(in: .whitespacesAndNewlines), forKey: bucketDefaultsKey)
        UserDefaults.standard.set(prefix.trimmingCharacters(in: .whitespacesAndNewlines), forKey: prefixDefaultsKey)

        let idTrimmed = accessKeyId.trimmingCharacters(in: .whitespacesAndNewlines)
        let secTrimmed = accessKeySecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let idOK = Keychain.set(idTrimmed, key: accessKeyIdKeychainKey)
            && Keychain.get(accessKeyIdKeychainKey) == idTrimmed
        let secOK = Keychain.set(secTrimmed, key: accessKeySecretKeychainKey)
            && Keychain.get(accessKeySecretKeychainKey) == secTrimmed
        return idOK && secOK
    }

    static func clearAll() {
        UserDefaults.standard.set("", forKey: endpointDefaultsKey)
        UserDefaults.standard.set("", forKey: bucketDefaultsKey)
        UserDefaults.standard.set("", forKey: prefixDefaultsKey)
        _ = Keychain.set("", key: accessKeyIdKeychainKey)
        _ = Keychain.set("", key: accessKeySecretKeychainKey)
    }
}

// MARK: - Upload Result & Errors

struct DiaryOSSUploadResult: Sendable {
    var ossKey: String
    var ossURL: String
}

enum DiaryOSSError: LocalizedError {
    case notConfigured
    case invalidEndpoint
    case localFileMissing
    case httpError(Int, String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "OSS 尚未配置"
        case .invalidEndpoint:
            return "OSS Endpoint 或 Bucket 格式不正确"
        case .localFileMissing:
            return "本地照片文件不存在"
        case .httpError(let code, let detail):
            return detail.isEmpty ? "OSS 请求失败 (HTTP \(code))" : "OSS 请求失败 (HTTP \(code))：\(detail)"
        case .networkError(let msg):
            return "OSS 网络异常：\(msg)"
        }
    }
}

// MARK: - Lightweight Pure-Swift Aliyun OSS V1 Signer & Uploader (HMAC-SHA1)
//
// P1-4 (2026-12-22): official OSS Swift SDK v2 pilot evaluated and deferred.
// alibabacloud-oss-swift-sdk-v2 (all releases incl. 0.4.0) declares
// CoreOffice/XMLCoder >= 0.17.1, which cannot co-resolve with the P1-2
// CoreXLSX shadow dual-run (maxdesiatov/XMLCoder 0.14.0..<0.15.0; verified
// via `swift package resolve`). Its presign API is also async while
// signedGetURL is called synchronously from photo views (UI frozen), and
// a future SDK migration must preserve private-bucket behaviour.
// Revisit when CoreXLSX shadow is retired or XMLCoder versions align;
// DiaryOSSTests pins this signer's behaviour as the swap baseline.

enum DiaryOSSUploader {
    static let objectACLHeaderName = "x-oss-object-acl"
    static let privateObjectACL = "private"

    private static let httpDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return fmt
    }()

    /// Builds `<prefix>/yyyy/MM/dd/<localFileName>` in Asia/Shanghai timezone.
    static func objectKey(for photo: DiaryPhoto, prefix: String) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DiaryCalendar.shanghaiTimeZone
        let comps = cal.dateComponents([.year, .month, .day], from: photo.createdAt)
        let datePath = String(format: "%04d/%02d/%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
        let fileName = DiaryPhotoStore.sanitizedFileName(photo.localFileName)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanPrefix = prefix
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .joined(separator: "/")
        if cleanPrefix.isEmpty {
            return "\(datePath)/\(fileName)"
        }
        return "\(cleanPrefix)/\(datePath)/\(fileName)"
    }

    static func canonicalURLString(bucket: String, endpointHost: String, objectKey: String) -> String {
        "https://\(bucket).\(endpointHost)/\(objectKey)"
    }

    /// Builds CanonicalizedOSSHeaders per Aliyun OSS V1 specification:
    /// lowercase `x-oss-*` header names, trim values, sort lexicographically,
    /// and append `name:value\n` for each header (empty string when none).
    static func canonicalizedOSSHeaders(_ headers: [String: String]) -> String {
        var grouped: [String: [String]] = [:]
        for (rawName, rawValue) in headers {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard name.hasPrefix("x-oss-") else { continue }
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            grouped[name, default: []].append(value)
        }
        guard !grouped.isEmpty else { return "" }
        return grouped.keys.sorted().map { key in
            "\(key):\(grouped[key, default: []].joined(separator: ","))\n"
        }.joined()
    }

    static func signV1(
        method: String,
        contentMD5: String = "",
        contentType: String = "",
        dateHeader: String,
        ossHeaders: [String: String] = [:],
        canonicalizedResource: String,
        secret: String
    ) -> String {
        let canonicalOSSHeaders = canonicalizedOSSHeaders(ossHeaders)
        let stringToSign = "\(method)\n\(contentMD5)\n\(contentType)\n\(dateHeader)\n\(canonicalOSSHeaders)\(canonicalizedResource)"
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(stringToSign.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    /// Generates a temporary signed GET URL for viewing private bucket objects.
    static func signedGetURL(for ossKey: String, config: DiaryOSSConfig, expiresIn: TimeInterval = 3600) -> URL? {
        guard config.isConfigured else { return nil }
        let bucket = config.normalizedBucket
        let host = config.normalizedEndpointHost
        let cleanKey = ossKey.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanKey.isEmpty else { return nil }

        let expires = Int64(Date().timeIntervalSince1970 + expiresIn)
        let resource = "/\(bucket)/\(cleanKey)"
        let sig = signV1(
            method: "GET",
            contentMD5: "",
            contentType: "",
            dateHeader: String(expires),
            canonicalizedResource: resource,
            secret: config.trimmedAccessKeySecret
        )
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "\(bucket).\(host)"
        comps.path = "/\(cleanKey)"
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encKeyId = config.trimmedAccessKeyId.addingPercentEncoding(withAllowedCharacters: allowed) ?? config.trimmedAccessKeyId
        let encSig = sig.addingPercentEncoding(withAllowedCharacters: allowed) ?? sig
        comps.percentEncodedQuery = "OSSAccessKeyId=\(encKeyId)&Expires=\(expires)&Signature=\(encSig)"
        return comps.url
    }

    /// Uploads a compressed local JPEG photo to Aliyun OSS at `prefix/yyyy/MM/dd/<fileName>`.
    static func uploadPhoto(_ photo: DiaryPhoto, config: DiaryOSSConfig) async throws -> DiaryOSSUploadResult {
        guard config.isConfigured else { throw DiaryOSSError.notConfigured }
        guard let imageData = DiaryPhotoStore.readData(fileName: photo.localFileName), !imageData.isEmpty else {
            throw DiaryOSSError.localFileMissing
        }

        let bucket = config.normalizedBucket
        let host = config.normalizedEndpointHost
        let key = objectKey(for: photo, prefix: config.normalizedPrefix)
        let urlString = canonicalURLString(bucket: bucket, endpointHost: host, objectKey: key)
        guard let url = URL(string: urlString) else {
            throw DiaryOSSError.invalidEndpoint
        }

        let dateHeader = httpDateFormatter.string(from: Date())
        let resource = "/\(bucket)/\(key)"
        let ossHeaders = [objectACLHeaderName: privateObjectACL]
        let signature = signV1(
            method: "PUT",
            contentMD5: "",
            contentType: "image/jpeg",
            dateHeader: dateHeader,
            ossHeaders: ossHeaders,
            canonicalizedResource: resource,
            secret: config.trimmedAccessKeySecret
        )

        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = "PUT"
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        req.setValue(dateHeader, forHTTPHeaderField: "Date")
        req.setValue(privateObjectACL, forHTTPHeaderField: objectACLHeaderName)
        req.setValue("OSS \(config.trimmedAccessKeyId):\(signature)", forHTTPHeaderField: "Authorization")
        req.httpBody = imageData

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw DiaryOSSError.networkError(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            let detail = extractOSSErrorCode(from: data)
            throw DiaryOSSError.httpError(status, detail)
        }
        return DiaryOSSUploadResult(ossKey: key, ossURL: urlString)
    }

    /// Lightweight connectivity & signature check (`GET /?max-keys=1`).
    static func testConnection(config: DiaryOSSConfig) async throws -> String {
        guard config.isConfigured else { throw DiaryOSSError.notConfigured }
        let bucket = config.normalizedBucket
        let host = config.normalizedEndpointHost
        guard let url = URL(string: "https://\(bucket).\(host)/?max-keys=1") else {
            throw DiaryOSSError.invalidEndpoint
        }

        let dateHeader = httpDateFormatter.string(from: Date())
        let resource = "/\(bucket)/"
        let signature = signV1(
            method: "GET",
            contentMD5: "",
            contentType: "",
            dateHeader: dateHeader,
            canonicalizedResource: resource,
            secret: config.trimmedAccessKeySecret
        )

        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue(dateHeader, forHTTPHeaderField: "Date")
        req.setValue("OSS \(config.trimmedAccessKeyId):\(signature)", forHTTPHeaderField: "Authorization")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw DiaryOSSError.networkError(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 {
            return "OSS 连接与签名校验成功 ✓"
        }
        let code = extractOSSErrorCode(from: data)
        if status == 403 && code == "AccessDenied" {
            return "OSS Bucket 可达（当前 Key 无列举权限，但仅写入权限仍可正常上传）"
        }
        throw DiaryOSSError.httpError(status, code)
    }

    private static func extractOSSErrorCode(from data: Data) -> String {
        guard let xml = String(data: data.prefix(2048), encoding: .utf8) else { return "" }
        if let start = xml.range(of: "<Code>"),
           let end = xml.range(of: "</Code>", range: start.upperBound..<xml.endIndex) {
            return String(xml[start.upperBound..<end.lowerBound])
        }
        return xml.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(80)
            .description
    }
}
