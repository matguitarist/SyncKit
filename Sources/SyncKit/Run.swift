import Foundation

/// What an app gives sync: its records, and how to take others in. Called off the main thread.
public protocol SyncStore: Sendable {
    /// Every record that isn't deleted, with every field this version knows, empty ones as null.
    func records() throws -> SyncRecords
    /// Once, on a device's first sync, when the folder already has something: `remote` and what's here become one, each
    /// thing under one id. Gives the records that can't be kept yet. Keep a copy of what was here first.
    func join(_ remote: SyncRecords) throws -> Set<String>
    /// Puts in what other devices changed. `known` has each record whole. A field that's no longer as it was `sent` was
    /// edited meanwhile, and stays: the next sync sends it. Gives the records that can't be kept yet, such as a copy
    /// whose item hasn't come: they aren't taken for deleted, and come again with every sync.
    func apply(_ incoming: SyncRecords, sent: SyncRecords, known: SyncRecords) throws -> Set<String>
    /// The person's own pictures that records name, sent and fetched as files.
    var files: Set<String> { get throws }
    func readFile(_ name: String) -> Data?
    func keepFile(_ name: String, _ data: Data) throws
}

extension SyncStore {
    public var files: Set<String> { get throws { [] } }
    public func readFile(_ name: String) -> Data? { nil }
    public func keepFile(_ name: String, _ data: Data) throws {}
}

extension SyncEngine {
    /// One whole sync. The state is to be saved after it, never before: a state ahead of the store would take what
    /// didn't arrive for an edit made here.
    public mutating func run(_ store: some SyncStore) throws -> SyncProblem? {
        if state.isNew {
            // All of it, or a device would push what it has over what it couldn't read.
            if let problem = try pull().problem { throw problem }
            if !state.fields.isEmpty { state.held = try store.join(state.fields) }
        }
        let sent = try store.records()
        let incoming = try sync(current: sent)
        let all = incoming.fields.merging(heldAgain().fields) { new, _ in new }
        if !all.isEmpty { state.held = try store.apply(all, sent: sent, known: state.fields) }
        try syncFiles(try store.files, read: store.readFile, keep: store.keepFile)
        return incoming.problem
    }
}
