import CryptoKit
import Foundation

/// What a device needs to reach a bucket: one line, `sync-bucket:1:` and base64url of JSON.
/// It never holds the passphrase, so whoever has it can delete files but not read them.
public struct SyncBucketKey: Codable, Equatable, Sendable {
    public var endpoint: String
    public var region: String
    public var bucket: String
    public var prefix: String
    public var accessKey: String
    public var secret: String

    /// How the line starts. A key made by Slipway or Thimble reads too.
    public static let scheme = "sync-bucket:1:"
    private static let known = [scheme, "slipway-sync:1:", "thimble-sync:1:"]

    public init(endpoint: String, region: String = "auto", bucket: String, prefix: String = "", accessKey: String, secret: String) {
        self.endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while self.endpoint.hasSuffix("/") { self.endpoint.removeLast() }
        let region = region.trimmingCharacters(in: .whitespacesAndNewlines)
        self.region = region.isEmpty ? "auto" : region
        self.bucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        self.prefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ \n\t"))
        self.accessKey = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(endpoint: try c.decode(String.self, forKey: .endpoint),
                  region: try c.decodeIfPresent(String.self, forKey: .region) ?? "auto",
                  bucket: try c.decode(String.self, forKey: .bucket),
                  prefix: try c.decodeIfPresent(String.self, forKey: .prefix) ?? "",
                  accessKey: try c.decode(String.self, forKey: .accessKey),
                  secret: try c.decode(String.self, forKey: .secret))
    }

    /// Reads a pasted or scanned key, forgiving spaces and line breaks.
    public init?(text: String) {
        let compact = text.filter { !$0.isWhitespace }
        guard let scheme = Self.known.first(where: compact.hasPrefix) else { return nil }
        var body = String(compact.dropFirst(scheme.count))
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while body.count % 4 != 0 { body += "=" }
        guard let data = Data(base64Encoded: body), let key = try? JSONDecoder().decode(Self.self, from: data), key.isUsable else { return nil }
        self = key
    }

    public var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(self)) ?? Data()
        let body = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return Self.scheme + body
    }

    /// HTTPS, or plain HTTP only to this Mac, for a test server.
    public var endpointURL: URL? {
        guard let url = URL(string: endpoint), let host = url.host, !host.isEmpty, url.query == nil else { return nil }
        switch url.scheme?.lowercased() {
        case "https": return url
        case "http": return ["localhost", "127.0.0.1", "::1"].contains(host) ? url : nil
        default: return nil
        }
    }

    public var isUsable: Bool {
        endpointURL != nil && !bucket.isEmpty && !bucket.contains("/") && !accessKey.isEmpty && !secret.isEmpty
    }

    /// How settings name it: the bucket, and where it is.
    public var displayName: String {
        let host = endpointURL?.host ?? endpoint
        return prefix.isEmpty ? "\(bucket) · \(host)" : "\(bucket)/\(prefix) · \(host)"
    }
}

/// AWS Signature Version 4, as S3-compatible services want it. Written here, so no SDK comes with it.
public enum SigV4 {
    public static let emptyHash = hex(SHA256.hash(data: Data()))

    /// The headers to send: those given, plus `x-amz-date`, `x-amz-content-sha256`, and `Authorization`.
    public static func sign(method: String, url: URL, query: [(String, String)] = [], headers: [String: String] = [:],
                            payloadHash: String, accessKey: String, secret: String, region: String,
                            service: String = "s3", date: Date) -> [String: String] {
        let stamp = Self.stamp(date)
        let day = String(stamp.prefix(8))
        var all = headers
        all["x-amz-date"] = stamp
        all["x-amz-content-sha256"] = payloadHash
        var signed: [String: String] = [:]
        for (name, value) in all { signed[name.lowercased()] = value.trimmingCharacters(in: .whitespaces) }
        signed["host"] = hostHeader(url)
        let names = signed.keys.sorted()
        let canonical = [
            method,
            encodePath(url.path(percentEncoded: false)),
            canonicalQuery(query),
            names.map { "\($0):\(signed[$0]!)\n" }.joined(),
            names.joined(separator: ";"),
            payloadHash,
        ].joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let toSign = ["AWS4-HMAC-SHA256", stamp, scope, hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        var key = SymmetricKey(data: Data("AWS4\(secret)".utf8))
        for part in [day, region, service, "aws4_request"] {
            key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key)))
        }
        let signature = hex(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: key))
        all["Authorization"] = "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(names.joined(separator: ";")), Signature=\(signature)"
        return all
    }

    public static func canonicalQuery(_ query: [(String, String)]) -> String {
        // Encoded, everything is ASCII, so sorting strings sorts bytes as S3 does.
        let pairs: [(String, String)] = query.map { pair -> (String, String) in
            (encode(pair.0, slash: true), encode(pair.1, slash: true))
        }
        let sorted = pairs.sorted { (a: (String, String), b: (String, String)) -> Bool in
            a.0 == b.0 ? a.1 < b.1 : a.0 < b.0
        }
        return sorted.map { pair -> String in pair.0 + "=" + pair.1 }.joined(separator: "&")
    }

    static func hostHeader(_ url: URL) -> String {
        let host = url.host ?? ""
        guard let port = url.port else { return host }
        let isDefault = (url.scheme == "https" && port == 443) || (url.scheme == "http" && port == 80)
        return isDefault ? host : "\(host):\(port)"
    }

    static func encodePath(_ path: String) -> String {
        path.isEmpty ? "/" : encode(path, slash: false)
    }

    /// RFC 3986: only letters, digits, and `-._~` stay as they are.
    static func encode(_ text: String, slash: Bool) -> String {
        var out = ""
        for byte in text.utf8 {
            if unreserved.contains(byte) || (byte == 0x2F && !slash) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    private static let unreserved: Set<UInt8> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// The sync folder kept in an S3-compatible bucket. Paths are keys under the key's prefix. Calls
/// block, since the sync engine runs off the main thread and expects a folder's plain calls.
public struct SyncBucket: SyncFolder {
    public let key: SyncBucketKey
    private let now: @Sendable () -> Date

    public init(key: SyncBucketKey, now: @escaping @Sendable () -> Date = { Date() }) {
        self.key = key
        self.now = now
    }

    private func objectKey(_ path: String) -> String {
        key.prefix.isEmpty ? path : "\(key.prefix)/\(path)"
    }

    public func list(_ path: String) throws -> [String] {
        let folder = objectKey(path).trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
        var names: [String] = []
        var token: String?
        repeat {
            var query = [("list-type", "2"), ("prefix", folder), ("delimiter", "/")]
            if let token { query.append(("continuation-token", token)) }
            let (data, _) = try send("GET", path: "", query: query, accept: [200])
            let page = SyncBucketListing.parse(data)
            for full in page.keys + page.prefixes where full.hasPrefix(folder) {
                let name = String(full.dropFirst(folder.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !name.isEmpty, !name.hasPrefix("."), !names.contains(name) { names.append(name) }
            }
            token = page.isTruncated ? page.nextToken : nil
        } while token != nil
        return names
    }

    public func read(_ path: String) throws -> Data? {
        let (data, status) = try send("GET", path: objectKey(path), accept: [200, 404])
        guard status == 404 else { return data }
        // A missing file is nil; a missing bucket must never look like an empty one.
        if case .noBucket = Self.problem(status: status, body: data), SyncBucketListing.parse(data).errorCode != "NoSuchKey" {
            throw SyncProblem.noBucket
        }
        return nil
    }

    public func write(_ data: Data, to path: String) throws {
        _ = try send("PUT", path: objectKey(path), body: data, accept: [200])
    }

    /// Only if nothing is there yet, so two devices setting up at once can't make two vaults.
    public func writeNew(_ data: Data, to path: String) throws {
        let (_, status) = try send("PUT", path: objectKey(path), headers: ["If-None-Match": "*"], body: data, accept: [200, 412])
        if status == 412 { throw SyncProblem.alreadyThere }
    }

    public func delete(_ path: String) throws {
        _ = try send("DELETE", path: objectKey(path), accept: [200, 204, 404])
    }

    // MARK: Requests

    private func url(for path: String, query: [(String, String)]) throws -> URL {
        guard let base = key.endpointURL else { throw SyncProblem.unexpected(0, "endpoint") }
        var text = base.absoluteString + "/" + SigV4.encode(key.bucket, slash: true)
        if !path.isEmpty { text += "/" + SigV4.encode(path, slash: false) }
        if !query.isEmpty { text += "?" + SigV4.canonicalQuery(query) }
        guard let url = URL(string: text) else { throw SyncProblem.unexpected(0, "path") }
        return url
    }

    private func send(_ method: String, path: String, query: [(String, String)] = [], headers: [String: String] = [:],
                      body: Data? = nil, accept: Set<Int>) throws -> (Data, Int) {
        let url = try url(for: path, query: query)
        let hash = body.map { SigV4.hex(SHA256.hash(data: $0)) } ?? SigV4.emptyHash
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        let signed = SigV4.sign(method: method, url: url, query: query, headers: headers, payloadHash: hash,
                                accessKey: key.accessKey, secret: key.secret, region: key.region, date: now())
        for (name, value) in signed { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try Web.send(request)
        let status = response.statusCode
        if accept.contains(status) { return (data, status) }
        throw Self.problem(status: status, body: data)
    }

    static func problem(status: Int, body: Data) -> SyncProblem {
        let code = SyncBucketListing.parse(body).errorCode ?? ""
        switch code {
        case "SignatureDoesNotMatch", "InvalidAccessKeyId": return .wrongKey
        case "AccessDenied": return .notAllowed
        case "NoSuchBucket": return .noBucket
        case "RequestTimeTooSkewed": return .clockOff
        default: break
        }
        switch status {
        case 401: return .wrongKey
        case 403: return .notAllowed
        case 404: return .noBucket
        default: return .unexpected(status, code)
        }
    }
}

/// The few parts of S3's XML that sync reads: a listing's keys and folders, and an error's code.
struct SyncBucketListing {
    var keys: [String] = []
    var prefixes: [String] = []
    var isTruncated = false
    var nextToken: String?
    var errorCode: String?

    static func parse(_ data: Data) -> SyncBucketListing {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.result
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var result = SyncBucketListing()
        private var path: [String] = []
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            path.append(name)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let parent = path.dropLast().last
            switch (parent, name) {
            case ("Contents", "Key"): result.keys.append(text)
            case ("CommonPrefixes", "Prefix"): result.prefixes.append(text)
            case (_, "IsTruncated"): result.isTruncated = text == "true"
            case (_, "NextContinuationToken"): result.nextToken = text
            case ("Error", "Code"): result.errorCode = text
            default: break
            }
            path.removeLast()
            text = ""
        }
    }
}