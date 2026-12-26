import CryptoKit
import Foundation

/// What sync reads and writes: a folder on disk (`SyncFileFolder`) or a bucket (`SyncBucket`).
public protocol SyncFolder: Sendable {
    /// File names in a folder, empty if it doesn't exist yet.
    func list(_ path: String) throws -> [String]
    func read(_ path: String) throws -> Data?
    func write(_ data: Data, to path: String) throws
    func delete(_ path: String) throws
    /// Writes only if nothing is there yet. A folder can't promise that, so it just writes.
    func writeNew(_ data: Data, to path: String) throws
    /// Looks again at what's there. Called before each sync (`SyncKeeper` does), for a folder that keeps its own list.
    func refresh() throws
}

extension SyncFolder {
    public func writeNew(_ data: Data, to path: String) throws { try write(data, to: path) }
    public func refresh() throws {}
}

/// Every record's fields, by "kind/id".
public typealias SyncRecords = [String: [String: JSONValue]]

/// What a device remembers between syncs. It stays on the device.
public struct SyncState: Codable, Equatable, Sendable {
    public var device: String
    public var clock = SyncClock()
    public var nextSeq = 1
    /// The newest change file taken in from each other device.
    public var applied: [String: Int] = [:]
    /// Every record's fields as last agreed, by "kind/id".
    public var fields: SyncRecords = [:]
    public var clocks: [String: [String: SyncClock]] = [:]
    public var filesSinceSnapshot = 0
    /// Records this version couldn't make sense of, kept so they aren't taken for deleted.
    public var held: Set<String> = []
    /// The fields this version listed for each kind last time. A field that wasn't listed and now is
    /// arrived with a new build: what the store holds for it is a default, not something the person typed.
    public var listed: [String: Set<String>] = [:]

    public init(device: String) { self.device = device }

    /// Never synced: what's in the folder has to be joined first.
    public var isNew: Bool { nextSeq == 1 && applied.isEmpty && fields.isEmpty }

    private enum CodingKeys: String, CodingKey { case device, clock, nextSeq, applied, fields, clocks, filesSinceSnapshot, held, listed }

    /// Each part is optional but the device, so a state written by an older version still reads.
    /// One that didn't read would start over, and send every field again as if it were new.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        device = try values.decode(String.self, forKey: .device)
        clock = try values.decodeIfPresent(SyncClock.self, forKey: .clock) ?? SyncClock()
        nextSeq = try values.decodeIfPresent(Int.self, forKey: .nextSeq) ?? 1
        applied = try values.decodeIfPresent([String: Int].self, forKey: .applied) ?? [:]
        fields = try values.decodeIfPresent(SyncRecords.self, forKey: .fields) ?? [:]
        clocks = try values.decodeIfPresent([String: [String: SyncClock]].self, forKey: .clocks) ?? [:]
        filesSinceSnapshot = try values.decodeIfPresent(Int.self, forKey: .filesSinceSnapshot) ?? 0
        held = try values.decodeIfPresent(Set<String>.self, forKey: .held) ?? []
        listed = try values.decodeIfPresent([String: Set<String>].self, forKey: .listed) ?? [:]
    }
}

/// What a sync changed here: for each record, only the fields another device won.
public struct SyncIncoming: Equatable, Sendable {
    public var fields: SyncRecords = [:]
    public var problem: SyncProblem?
    public var isEmpty: Bool { fields.isEmpty }

    public init() {}
}

/// Merges by field: the newest change to each field wins, and edits to different fields of a record
/// both survive. Merging in any order gives the same result, so a file can arrive late or twice.
public struct SyncEngine: Sendable {
    public static let deletedField = "_deleted"
    static let snapshotEvery = 200

    public var state: SyncState
    private let key: SymmetricKey
    private let folder: any SyncFolder
    private let now: @Sendable () -> Date

    public init(state: SyncState, key: SymmetricKey, folder: any SyncFolder, now: @escaping @Sendable () -> Date = { Date() }) {
        self.state = state
        self.key = key
        self.folder = folder
        self.now = now
    }

    private mutating func tick() -> SyncClock {
        let wall = Int64(now().timeIntervalSince1970 * 1000)
        if wall > state.clock.ms {
            state.clock = SyncClock(ms: wall, n: 0, d: state.device)
        } else {
            state.clock = SyncClock(ms: state.clock.ms, n: state.clock.n + 1, d: state.device)
        }
        return state.clock
    }

    /// Writes what changed here since last time, then takes in what's new from other devices.
    /// `current` is every record as it stands: the difference from last time is the local change.
    /// A problem with another device's files doesn't lose anything: it's reported, and tried again.
    public mutating func sync(current: SyncRecords) throws -> SyncIncoming {
        var incoming = SyncIncoming()
        let ops = localChanges(current, adopting: &incoming)
        if !ops.isEmpty {
            // Written before it counts as known, so a failed write is simply tried again.
            try writeBatch(ops)
            for op in ops { merge(op) }
        }
        try takeInAll(&incoming)
        if state.filesSinceSnapshot >= Self.snapshotEvery { try? writeSnapshot() }
        return incoming
    }

    /// The vault there now, after a fresh look.
    func vault() throws -> SyncVault? {
        try folder.refresh()
        return try SyncVault.read(in: folder)
    }

    /// Only takes in what's there, and says nothing of what's here: for a device's first sync.
    public mutating func pull() throws -> SyncIncoming {
        var incoming = SyncIncoming()
        try takeInAll(&incoming)
        return incoming
    }

    private mutating func takeInAll(_ incoming: inout SyncIncoming) throws {
        for device in try folder.list("devices") where device != state.device && !device.hasPrefix(".") {
            do {
                try takeIn(device: device, incoming: &incoming)
            } catch let problem as SyncProblem {
                switch problem {
                case .unreadableFile, .newerFormat: incoming.problem = problem
                default: throw problem
                }
            } catch {
                incoming.problem = .unreadableFile(device)
            }
        }
    }

    /// `current` lists every field this version knows, with empty ones as null. A field in the
    /// state that isn't listed came from a newer version, and passes through untouched.
    /// A field this version lists for the first time takes what sync already knows, through `adopting`:
    /// the store only has its default, after a build that didn't know the field had it dropped.
    private mutating func localChanges(_ current: SyncRecords, adopting: inout SyncIncoming) -> [SyncOp] {
        state.held.subtract(current.keys)
        let before = state.listed
        // Exactly this build's fields, so one that a build dropped counts as new when it comes back.
        // A kind with no records here keeps what it had.
        var now: [String: Set<String>] = [:]
        for (record, values) in current { now[Self.split(record).0, default: []].formUnion(values.keys) }
        state.listed.merge(now) { _, new in new }
        var ops: [SyncOp] = []
        for (record, values) in current {
            let known = state.fields[record] ?? [:]
            let (kind, id) = Self.split(record)
            let wasListed = before[kind]
            // First, so it's in place before the fields that bring the record back.
            if known[Self.deletedField] == .bool(true) {
                ops.append(SyncOp(k: kind, id: id, f: Self.deletedField, v: .bool(false), c: tick()))
            }
            for (field, value) in values where (known[field] ?? .null) != value {
                if let wasListed, !wasListed.contains(field), let agreed = known[field] {
                    adopting.fields[record, default: [:]][field] = agreed
                    continue
                }
                ops.append(SyncOp(k: kind, id: id, f: field, v: value, c: tick()))
            }
        }
        for (record, known) in state.fields where current[record] == nil && !state.held.contains(record) {
            guard known[Self.deletedField] != .bool(true) else { continue }
            let (kind, id) = Self.split(record)
            ops.append(SyncOp(k: kind, id: id, f: Self.deletedField, v: .bool(true), c: tick()))
        }
        return ops
    }

    /// Records set aside as unreadable, to try again now that this version may understand them.
    public func heldAgain() -> SyncIncoming {
        var incoming = SyncIncoming()
        for record in state.held { incoming.fields[record] = state.fields[record] }
        return incoming
    }

    // MARK: Files

    /// Beside `devices/`: the person's own pictures, one sealed file each. A name is one picture for good.
    public static let filesFolder = "files"

    /// Sends each of `names` that's here and not there, and fetches each that's there and not here.
    public func syncFiles(_ names: Set<String>, read: (String) -> Data?, keep: (String, Data) throws -> Void) throws {
        guard !names.isEmpty else { return }
        let there = Set(try folder.list(Self.filesFolder))
        for name in names.sorted() where !name.contains("/") {
            let path = "\(Self.filesFolder)/\(name).sealed"
            if let here = read(name) {
                if !there.contains("\(name).sealed") { try folder.write(try SyncCrypto.seal(here, key: key, name: path), to: path) }
            } else if there.contains("\(name).sealed"), let sealed = try folder.read(path) {
                guard let data = try? SyncCrypto.open(sealed, key: key, name: path) else { throw SyncProblem.unreadableFile(path) }
                try keep(name, data)
            }
        }
    }

    private func path(_ device: String, _ file: String) -> String { "devices/\(device)/\(file)" }
    private func batchName(_ seq: Int) -> String { String(format: "%010d.batch", seq) }
    private func snapshotName(_ seq: Int) -> String { String(format: "%010d.snapshot", seq) }

    private func encode(_ ops: [SyncOp]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SyncCrypto.padded(try encoder.encode(SyncBatch(ops: ops)))
    }

    private mutating func writeBatch(_ ops: [SyncOp]) throws {
        // Past anything already there: a crash can leave a file written but not remembered,
        // and others may have read it, so its number can't be used again.
        let written = try folder.list("devices/\(state.device)").compactMap(Self.seq(of:)).max() ?? 0
        state.nextSeq = max(state.nextSeq, written + 1)
        let name = path(state.device, batchName(state.nextSeq))
        try folder.write(try SyncCrypto.seal(try encode(ops), key: key, name: name), to: name)
        state.nextSeq += 1
        state.filesSinceSnapshot += 1
    }

    /// Everything known, then this device's older files are removed, so the folder doesn't grow forever.
    private mutating func writeSnapshot() throws {
        var ops: [SyncOp] = []
        for (record, values) in state.fields {
            let (kind, id) = Self.split(record)
            for (field, value) in values {
                ops.append(SyncOp(k: kind, id: id, f: field, v: value, c: state.clocks[record]?[field] ?? SyncClock()))
            }
        }
        let seq = state.nextSeq
        let name = path(state.device, snapshotName(seq))
        try folder.write(try SyncCrypto.seal(try encode(ops), key: key, name: name), to: name)
        state.nextSeq += 1
        state.filesSinceSnapshot = 0
        for file in try folder.list("devices/\(state.device)") {
            if let older = Self.seq(of: file), older < seq { try folder.delete(path(state.device, file)) }
        }
    }

    private static func seq(of file: String) -> Int? {
        guard file.hasSuffix(".batch") || file.hasSuffix(".snapshot") else { return nil }
        return Int(file.prefix { $0 != "." })
    }

    /// In order, stopping at a gap: a file that hasn't arrived yet will on a later sync.
    private mutating func takeIn(device: String, incoming: inout SyncIncoming) throws {
        let files = try folder.list("devices/\(device)").compactMap { name in Self.seq(of: name).map { (seq: $0, name: name) } }
            .sorted { $0.seq < $1.seq }
        var applied = state.applied[device] ?? 0
        // A snapshot stands for everything before it, whose files may be gone.
        if let snapshot = files.last(where: { $0.name.hasSuffix(".snapshot") }), snapshot.seq > applied {
            if try take(device, snapshot.name, incoming: &incoming) { applied = snapshot.seq }
        }
        for file in files where file.seq > applied {
            guard file.seq == applied + 1, file.name.hasSuffix(".batch"),
                  try take(device, file.name, incoming: &incoming) else { break }
            applied = file.seq
        }
        state.applied[device] = applied
    }

    /// False when the file hasn't come down to this device yet.
    private mutating func take(_ device: String, _ file: String, incoming: inout SyncIncoming) throws -> Bool {
        let name = path(device, file)
        guard let sealed = try folder.read(name) else { return false }
        let plain: Data
        do {
            plain = try SyncCrypto.open(sealed, key: key, name: name)
        } catch {
            throw SyncProblem.unreadableFile(name)
        }
        let batch = try JSONDecoder().decode(SyncBatch.self, from: plain)
        guard batch.format == 1 else { throw SyncProblem.newerFormat }
        for op in batch.ops {
            if op.c > state.clock { state.clock.ms = op.c.ms; state.clock.n = op.c.n }
            if merge(op) { incoming.fields["\(op.k)/\(op.id)", default: [:]][op.f] = op.v }
        }
        return true
    }

    /// True if this is now the field's value.
    @discardableResult
    private mutating func merge(_ op: SyncOp) -> Bool {
        let record = "\(op.k)/\(op.id)"
        if let known = state.clocks[record]?[op.f], known >= op.c { return false }
        state.clocks[record, default: [:]][op.f] = op.c
        // Nothing of a deleted record is kept, here or in later snapshots, just that it's gone.
        if op.f == Self.deletedField, op.v == .bool(true) {
            state.fields[record] = [op.f: op.v]
            return true
        }
        if state.fields[record]?[Self.deletedField] == .bool(true), op.f != Self.deletedField { return false }
        state.fields[record, default: [:]][op.f] = op.v
        return true
    }

    private static func split(_ record: String) -> (String, String) {
        let parts = record.split(separator: "/", maxSplits: 1)
        return (String(parts.first ?? ""), String(parts.last ?? ""))
    }
}