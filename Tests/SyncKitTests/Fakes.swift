import Foundation
@testable import SyncKit

final class MemoryFolder: SyncFolder, @unchecked Sendable {
    private let lock = NSLock()
    var files: [String: Data] = [:]
    /// Files that haven't come down yet, as a slow service would behave.
    var hidden: Set<String> = []
    var isOffline = false

    private func reached<T>(_ work: () -> T) throws -> T {
        try lock.withLock {
            if isOffline { throw SyncProblem.offline }
            return work()
        }
    }
    func list(_ path: String) throws -> [String] {
        try reached { Array(Set(files.keys.filter { $0.hasPrefix(path + "/") }.map { String($0.dropFirst(path.count + 1).prefix { $0 != "/" }) })) }
    }
    func read(_ path: String) throws -> Data? { try reached { hidden.contains(path) ? nil : files[path] } }
    func write(_ data: Data, to path: String) throws { try reached { files[path] = data } }
    func writeNew(_ data: Data, to path: String) throws {
        if try reached({ files[path] != nil }) { throw SyncProblem.alreadyThere }
        try write(data, to: path)
    }
    func delete(_ path: String) throws { _ = try reached { files.removeValue(forKey: path) } }
}

/// Notes with a title and a text. One of kind "later" needs a note that has come.
final class Notes: SyncStore, @unchecked Sendable {
    private let lock = NSLock()
    private var all: SyncRecords = [:]
    private var pictures: [String: Data] = [:]
    private(set) var joins = 0
    /// Done between reading the records and taking others in, as someone typing would.
    var meanwhile: (@Sendable () -> Void)?

    subscript(id: String) -> [String: JSONValue]? {
        get { lock.withLock { all[id] } }
        set { lock.withLock { all[id] = newValue } }
    }
    func set(_ id: String, _ title: String, text: String? = nil) { self["note/" + id] = ["title": .string(title), "text": text.map(JSONValue.string) ?? .null] }
    func add(picture: String, _ data: Data) { lock.withLock { pictures[picture] = data } }
    var titles: [String] { lock.withLock { all.values.compactMap { if case .string(let title)? = $0["title"] { title } else { nil } }.sorted() } }

    func records() throws -> SyncRecords { lock.withLock { all } }

    func join(_ remote: SyncRecords) throws -> Set<String> {
        lock.withLock {
            joins += 1
            for (id, fields) in remote { all[id] = fields[SyncEngine.deletedField] == .bool(true) ? nil : fields }
        }
        return []
    }

    func apply(_ incoming: SyncRecords, sent: SyncRecords, known: SyncRecords) throws -> Set<String> {
        meanwhile?()
        return lock.withLock {
            var held: Set<String> = []
            for (id, fields) in incoming {
                let whole = known[id] ?? [:]
                if whole[SyncEngine.deletedField] == .bool(true) { all[id] = nil; continue }
                if id.hasPrefix("later/"), case .string(let note)? = whole["note"], all["note/" + note] == nil { held.insert(id); continue }
                guard var here = all[id] else { all[id] = whole.filter { $0.key != SyncEngine.deletedField }; continue }
                for (field, value) in fields where field != SyncEngine.deletedField && here[field] == sent[id]?[field] { here[field] = value }
                all[id] = here
            }
            return held
        }
    }

    var files: Set<String> { get throws { lock.withLock { Set(all.values.compactMap { if case .string(let name)? = $0["picture"] { name } else { nil } }) } } }
    func readFile(_ name: String) -> Data? { lock.withLock { pictures[name] } }
    func keepFile(_ name: String, _ data: Data) throws { add(picture: name, data) }
}

/// Google Drive's app folder, as much of it as sync asks for. Two files can have one name, as there.
final class FakeDrive: @unchecked Sendable {
    struct File { var id, name, createdTime: String; var data: Data }
    private let lock = NSLock()
    private(set) var files: [File] = []
    private(set) var requests = 0
    var goodToken = "good"
    /// Runs once, just before the next file is made: another device at the same moment.
    var beforeCreate: (() -> Void)?
    var pageSize = 1000

    func put(_ name: String, _ data: Data) { lock.withLock { make(name, data) } }
    private func make(_ name: String, _ data: Data) {
        files.append(File(id: "id\(files.count + 1)", name: name, createdTime: String(format: "2026-01-01T00:00:%02d.000Z", files.count), data: data))
    }

    func answer(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        let url = request.url!, method = request.httpMethod!
        func reply(_ status: Int, _ data: Data = Data()) -> (Data, HTTPURLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        func about(_ file: File) -> [String: Any] { ["id": file.id, "name": file.name, "createdTime": file.createdTime] }
        lock.withLock { requests += 1 }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(goodToken)" else { return reply(401) }
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let id = url.lastPathComponent
        if method == "POST" {
            let hook = lock.withLock { let hook = beforeCreate; beforeCreate = nil; return hook }
            hook?()
            // Four parts by empty lines: the first header, the name, the second header, the data.
            let body = request.httpBody!, gap = Data("\r\n\r\n".utf8)
            let start = body.range(of: gap)!.upperBound, end = body[start...].range(of: Data("\r\n--".utf8))!.lowerBound
            let json = try! JSONSerialization.jsonObject(with: body[start..<end]) as! [String: Any]
            let from = body[end...].range(of: gap)!.upperBound, to = body.range(of: Data("\r\n--".utf8), options: .backwards)!.lowerBound
            return lock.withLock {
                make(json["name"] as! String, Data(body[from..<to]))
                return reply(200, try! JSONSerialization.data(withJSONObject: about(files.last!)))
            }
        }
        return lock.withLock {
            if id == "files" {
                let from = Int(query["pageToken"] ?? "0")!, page = files.dropFirst(from).prefix(pageSize)
                var answer: [String: Any] = ["files": page.map(about)]
                if from + pageSize < files.count { answer["nextPageToken"] = "\(from + pageSize)" }
                return reply(200, try! JSONSerialization.data(withJSONObject: answer))
            }
            guard let index = files.firstIndex(where: { $0.id == id }) else { return reply(404) }
            switch method {
            case "GET": return reply(200, files[index].data)
            case "PATCH": files[index].data = request.httpBody!; return reply(200, Data("{}".utf8))
            case "DELETE": files.remove(at: index); return reply(204)
            default: return reply(400)
            }
        }
    }

    func folder(_ prefix: String = "app") -> SyncDrive {
        SyncDrive(prefix: prefix, token: { [self] isRefused in isRefused ? goodToken : "old" }, send: { [self] in answer($0) })
    }
}
