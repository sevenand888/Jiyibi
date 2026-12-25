// Synthetic OSS signing and URL fixtures; HTTP calls are replaced in tests.
import Foundation
import Testing
@testable import Bookkeeping

struct DiaryOSSTests {
    private func config(
        endpoint: String = "https://oss-cn-shanghai.aliyuncs.com",
        bucket: String = "example-photos",
        prefix: String = "diary/",
        id: String = "test-id",
        secret: String = "test-secret"
    ) -> DiaryOSSConfig {
        DiaryOSSConfig(
            endpoint: endpoint, bucket: bucket, prefix: prefix,
            accessKeyId: id, accessKeySecret: secret
        )
    }

    @Test func putSignatureMatchesKnownVector() {
        // StringToSign: PUT\n\nimage/jpeg\n<date>\nx-oss-object-acl:private\n/<bucket>/<key>
        let sig = DiaryOSSUploader.signV1(
            method: "PUT",
            contentType: "image/jpeg",
            dateHeader: "Tue, 22 Dec 2026 00:00:00 GMT",
            ossHeaders: [DiaryOSSUploader.objectACLHeaderName: DiaryOSSUploader.privateObjectACL],
            canonicalizedResource: "/example-photos/diary/2026/12/22/photo.jpg",
            secret: "test-secret"
        )
        #expect(sig == "Ii5tfa6efKq23aw8ylgXHhShIkA=")
    }

    @Test func getSignatureMatchesKnownVector() {
        let sig = DiaryOSSUploader.signV1(
            method: "GET",
            dateHeader: "1893456000",
            canonicalizedResource: "/example-photos/diary/2026/12/22/photo.jpg",
            secret: "test-secret"
        )
        #expect(sig == "mdy4RK7/MT9alaH+pMillyx9/7o=")
    }

    @Test func canonicalizedHeadersSortAndFilter() {
        let headers = [
            "X-OSS-Object-ACL": " private ",
            "x-oss-meta-b": "2",
            "Content-Type": "image/jpeg",
            "x-oss-meta-a": "1",
        ]
        #expect(
            DiaryOSSUploader.canonicalizedOSSHeaders(headers)
                == "x-oss-meta-a:1\nx-oss-meta-b:2\nx-oss-object-acl:private\n"
        )
        #expect(DiaryOSSUploader.canonicalizedOSSHeaders([:]) == "")
    }

    @Test func signedGetURLStructureAndChineseKey() throws {
        let url = try #require(
            DiaryOSSUploader.signedGetURL(
                for: "diary/2026/12/22/照片 1.jpg", config: config(), expiresIn: 3600
            )
        )
        #expect(url.scheme == "https")
        #expect(url.host == "example-photos.oss-cn-shanghai.aliyuncs.com")
        // Path keeps the raw key; URLComponents percent-encodes it.
        #expect(url.path == "/diary/2026/12/22/照片 1.jpg")
        let query = try #require(url.query)
        #expect(query.contains("OSSAccessKeyId=test-id"))
        #expect(query.contains("Expires="))
        #expect(query.contains("Signature="))
        // Signature must be percent-encoded (no raw +/= leaking into query).
        let sigPart = try #require(query.split(separator: "Signature=").last)
        #expect(!sigPart.contains("+"))
        #expect(!sigPart.contains("/"))
    }

    @Test func signedGetURLRejectsUnconfigured() {
        #expect(DiaryOSSUploader.signedGetURL(for: "a/b.jpg", config: config(secret: "")) == nil)
        #expect(DiaryOSSUploader.signedGetURL(for: "/", config: config()) == nil)
    }

    @Test func configNormalization() {
        // Bucket-prefixed endpoint host is stripped back to the region host.
        let c1 = config(endpoint: "https://example-photos.oss-cn-shanghai.aliyuncs.com/")
        #expect(c1.normalizedEndpointHost == "oss-cn-shanghai.aliyuncs.com")
        #expect(c1.isConfigured)
        let c2 = config(prefix: "/diary//2026/../x/")
        #expect(c2.normalizedPrefix == "diary/2026/x")
        #expect(!config(id: "  ").isConfigured)
    }

    @Test func objectKeyUsesShanghaiDateAndPrefix() {
        // 2026-12-21 17:10 UTC == 2026-12-22 01:10 Asia/Shanghai.
        let photo = DiaryPhoto(
            localFileName: "photo.jpg",
            createdAt: Date(timeIntervalSince1970: 1_797_873_000)
        )
        #expect(
            DiaryOSSUploader.objectKey(for: photo, prefix: "diary/")
                == "diary/2026/12/22/photo.jpg"
        )
        #expect(
            DiaryOSSUploader.objectKey(for: photo, prefix: "")
                == "2026/12/22/photo.jpg"
        )
    }
}
