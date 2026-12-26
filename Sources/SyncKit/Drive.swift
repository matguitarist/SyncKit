import Foundation

/// The sync folder kept in the app's own hidden folder of the person's Google Drive (`appDataFolder`): no other app sees
/// it, and it doesn't show in Drive. Drive has no paths there, so a file's name is its whole path, after `prefix`.
public final class SyncDrive: SyncFolder, @unchecked Sendable {
    /// Google's permission for that folder and nothing else.
    public static let scope = "https://www.googleapis.com/auth/drive.appdata"

    /// Sends a request with an access token. True asks for a new token: the last one was refused.
    public typealias Token = @Sendable (_ isRefused: Bool) throws -> String

    struct File: Decodable, Equatable {
        var id: String
        var name: String
        var createdTime: String
    }

    private struct Page: Decodable {
        var files: [File]
        var nextPageToken: String?
    }

    private let prefix: String
    private let token: Token
    private let send: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
    private let lock = NSLock()
    /// Every file, by path. One list a sync, whatever the number of devices.
    private var known: [String: File]?

    /// `prefix` keeps apart the apps, or the test copies, that share one Google Cloud project.
    public convenience init(prefix: String, token: @escaping Token) { self.init(prefix: prefix, token: token, send: { try Web.send($0) }) }

    init(prefix: String, token: @escaping Token, send: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.prefix = prefix + "/"
        self.token = token
        self.send = send
    }

    public func refresh() throws {
        let files = try all()
        lock.withLock { known = files }
    }

    private func files() throws -> [String: File] {
        if let known = lock.withLock({ known }) { return known }
        try refresh()
        return lock.withLock { known ?? [:] }
    }

    private func all() throws -> [String: File] {
        var found: [File] = []
        var next: String?
        repeat {
            var query = [URLQueryItem(name: "spaces", value: "appDataFolder"), URLQueryItem(name: "pageSize", value: "1000"),
                         URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,createdTime)")]
            if let next { query.append(URLQueryItem(name: "pageToken", value: next)) }
            let (data, _) = try request("GET", "drive/v3/files", query)
            guard let page = try? JSONDecoder().decode(Page.self, from: data) else { throw SyncProblem.unexpected(200, "list") }
            found += page.files
            next = page.nextPageToken
        } while next != nil
        return Self.first(found.filter { $0.name.hasPrefix(prefix) }.map { File(id: $0.id, name: String($0.name.dropFirst(prefix.count)), createdTime: $0.createdTime) })
    }

    /// Drive lets two files have one name. The first made is the one, on every device.
    static func first(_ files: [File]) -> [String: File] {
        Dictionary(files.map { ($0.name, $0) }) { a, b in (a.createdTime, a.id) <= (b.createdTime, b.id) ? a : b }
    }

    public func list(_ path: String) throws -> [String] {
        Array(Set(try files().keys.filter { $0.hasPrefix(path + "/") }.map { String($0.dropFirst(path.count + 1).prefix { $0 != "/" }) }))
    }

    public func read(_ path: String) throws -> Data? {
        guard let file = try files()[path] else { return nil }
        let (data, status) = try request("GET", "drive/v3/files/\(file.id)", [URLQueryItem(name: "alt", value: "media")], accept: [200, 404])
        return status == 404 ? nil : data
    }

    public func write(_ data: Data, to path: String) throws {
        if let file = try files()[path] {
            let (_, status) = try request("PATCH", "upload/drive/v3/files/\(file.id)", [URLQueryItem(name: "uploadType", value: "media")], body: data,
                                          type: "application/octet-stream", accept: [200, 404])
            if status == 200 { return }
        }
        let file = try create(data, path)
        lock.withLock { known?[path] = file }
    }

    /// Two devices can both make one at once: they look again, and the one that wasn't first takes its own back.
    public func writeNew(_ data: Data, to path: String) throws {
        try refresh()
        guard try files()[path] == nil else { throw SyncProblem.alreadyThere }
        let made = try create(data, path)
        try refresh()
        guard let first = try files()[path], first.id != made.id else { return }
        _ = try request("DELETE", "drive/v3/files/\(made.id)", accept: [200, 204, 404])
        throw SyncProblem.alreadyThere
    }

    public func delete(_ path: String) throws {
        guard let file = try files()[path] else { return }
        _ = try request("DELETE", "drive/v3/files/\(file.id)", accept: [200, 204, 404])
        lock.withLock { known?[path] = nil }
    }

    private func create(_ data: Data, _ path: String) throws -> File {
        let boundary = "sync-\(UUID().uuidString)"
        let about = try JSONSerialization.data(withJSONObject: ["name": prefix + path, "parents": ["appDataFolder"]])
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body += about + Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8) + data + Data("\r\n--\(boundary)--\r\n".utf8)
        let query = [URLQueryItem(name: "uploadType", value: "multipart"), URLQueryItem(name: "fields", value: "id,name,createdTime")]
        let (answer, _) = try request("POST", "upload/drive/v3/files", query, body: body, type: "multipart/related; boundary=\(boundary)")
        guard var file = try? JSONDecoder().decode(File.self, from: answer) else { throw SyncProblem.unexpected(200, "create") }
        file.name = path
        return file
    }

    @discardableResult
    private func request(_ method: String, _ path: String, _ query: [URLQueryItem] = [], body: Data? = nil, type: String? = nil,
                         accept: Set<Int> = [200]) throws -> (Data, Int) {
        guard let url = URL(string: "https://www.googleapis.com/\(path)")?.appending(queryItems: query) else { throw SyncProblem.unexpected(0, "path") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if let type { request.setValue(type, forHTTPHeaderField: "Content-Type") }
        for attempt in 0...3 {
            request.setValue("Bearer \(try token(attempt == 1))", forHTTPHeaderField: "Authorization")
            let (data, response) = try send(request)
            if accept.contains(response.statusCode) { return (data, response.statusCode) }
            let problem = Self.problem(status: response.statusCode, body: data)
            // An access token lasts an hour. A new one is asked for once.
            if problem == .signedOut, attempt == 0 { continue }
            throw problem
        }
        throw SyncProblem.signedOut
    }

    static func problem(status: Int, body: Data) -> SyncProblem {
        struct Answer: Decodable {
            struct Failure: Decodable {
                struct Reason: Decodable { var reason: String? }
                var errors: [Reason]?
            }
            var error: Failure?
        }
        let reason = (try? JSONDecoder().decode(Answer.self, from: body))?.error?.errors?.first?.reason ?? ""
        return switch (status, reason) {
        case (401, _): .signedOut
        case (_, "storageQuotaExceeded"): .full
        // Asked too often: as when it can't be reached, the next sync tries again.
        case (429, _), (403, "rateLimitExceeded"), (403, "userRateLimitExceeded"), (500..., _): .offline
        case (403, _): .notAllowed
        default: .unexpected(status, reason)
        }
    }
}
