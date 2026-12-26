import CryptoKit
import Foundation
import Testing
@testable import SyncKit

private let docs = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "docs")

private struct SigningCases: Decodable {
    struct Case: Decodable {
        var name, method, url, body, signedHeaders, signature: String
        var query: [[String]]
        var headers: [String: String]
    }
    var accessKey, secret, region, date: String
    var cases: [Case]
}

@Suite struct SyncBucketTests {
    @Test func signaturesMatchAmazonsExamples() throws {
        let cases = try JSONDecoder().decode(SigningCases.self, from: Data(contentsOf: docs.appendingPathComponent("sigv4-cases.json")))
        let date = try #require(ISO8601DateFormatter().date(from: cases.date))
        for test in cases.cases {
            let body = Data(test.body.utf8)
            let hash = body.isEmpty ? SigV4.emptyHash : SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            let headers = SigV4.sign(method: test.method, url: try #require(URL(string: test.url)),
                                     query: test.query.map { ($0[0], $0[1]) }, headers: test.headers, payloadHash: hash,
                                     accessKey: cases.accessKey, secret: cases.secret, region: cases.region, date: date)
            let auth = try #require(headers["Authorization"])
            #expect(auth.contains("SignedHeaders=\(test.signedHeaders),"), "\(test.name)")
            #expect(auth.hasSuffix("Signature=\(test.signature)"), "\(test.name): \(auth)")
            #expect(auth.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request"))
        }
    }

    @Test func aSyncKeySurvivesTheTripAndForgivesSpaces() throws {
        let key = SyncBucketKey(endpoint: "https://abc.r2.cloudflarestorage.com/", bucket: " slipway ", prefix: "/me/",
                                accessKey: "AK", secret: "s3cr+t/=")
        #expect(key.endpoint == "https://abc.r2.cloudflarestorage.com")
        #expect(key.prefix == "me")
        let text = key.text
        #expect(text.hasPrefix("sync-bucket:1:"))
        #expect(!text.contains("+") && !text.contains("/") && !text.contains("="))
        let pasted = String(text.prefix(30)) + "\n  " + String(text.dropFirst(30)) + " "
        #expect(SyncBucketKey(text: pasted) == key)
        #expect(SyncBucketKey(text: text.replacingOccurrences(of: "sync-bucket", with: "slipway-sync")) == key, "one made by Slipway")
        #expect(key.displayName == "slipway/me · abc.r2.cloudflarestorage.com")
    }

    @Test func aKeyThatCouldLeakIsRefused() {
        let plain = SyncBucketKey(endpoint: "http://bucket.example.com", bucket: "b", accessKey: "a", secret: "s")
        #expect(!plain.isUsable)
        #expect(SyncBucketKey(endpoint: "http://127.0.0.1:9000", bucket: "b", accessKey: "a", secret: "s").isUsable)
        #expect(!SyncBucketKey(endpoint: "https://x.com", bucket: "", accessKey: "a", secret: "s").isUsable)
        #expect(SyncBucketKey(text: plain.text) == nil)
        #expect(SyncBucketKey(text: "sync-bucket:1:not base64!") == nil)
        #expect(SyncBucketKey(text: "hello") == nil)
    }

    @Test func listingsAndErrorsAreRead() {
        let listing = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>b</Name><Prefix>me/devices/</Prefix>
        <IsTruncated>true</IsTruncated><NextContinuationToken>tok/en=</NextContinuationToken>
        <Contents><Key>me/devices/usage.sealed</Key><Size>1024</Size></Contents>
        <CommonPrefixes><Prefix>me/devices/A/</Prefix></CommonPrefixes><CommonPrefixes><Prefix>me/devices/B/</Prefix></CommonPrefixes>
        </ListBucketResult>
        """.utf8)
        let page = SyncBucketListing.parse(listing)
        #expect(page.keys == ["me/devices/usage.sealed"])
        #expect(page.prefixes == ["me/devices/A/", "me/devices/B/"])
        #expect(page.isTruncated && page.nextToken == "tok/en=")

        let error = Data("<Error><Code>RequestTimeTooSkewed</Code><Message>m</Message></Error>".utf8)
        #expect(SyncBucket.problem(status: 403, body: error) == .clockOff)
        #expect(SyncBucket.problem(status: 403, body: Data("<Error><Code>SignatureDoesNotMatch</Code></Error>".utf8)) == .wrongKey)
        #expect(SyncBucket.problem(status: 404, body: Data("<Error><Code>NoSuchBucket</Code></Error>".utf8)) == .noBucket)
        #expect(SyncBucket.problem(status: 403, body: Data()) == .notAllowed)
        #expect(SyncBucket.problem(status: 500, body: Data()) == .unexpected(500, ""))
    }
}

