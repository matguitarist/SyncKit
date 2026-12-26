import CryptoKit
import Foundation
import Testing
@testable import SyncKit

/// docs/vectors: the same sync, done by SyncKit (`swift`) and by AndroidLib (`kotlin`). Each has to read both.
/// SYNC_VECTORS=<folder> writes SyncKit's again; AndroidLib's tests write theirs the same way.
@Suite struct VectorTests {
    static let phrase = "café vector phrase"
    static let expected: SyncRecords = ["note/1": ["title": "Été", "text": "From B", "stars": .number(4.5), "count": 1999, "done": .bool(true), "picture": "photo-1.webp"],
                                        // Its text was never anything: that isn't said.
                                        "note/3": ["title": "Edit 205"]]
    static let docs = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "docs/vectors")

    @Test(arguments: ["swift", "kotlin"], ["open", "locked"]) func reads(_ writer: String, _ kind: String) throws {
        let folder = SyncFileFolder(root: Self.docs.appending(path: "\(writer)/\(kind)"))
        let vault = try #require(try SyncVault.read(in: folder))
        #expect(vault.isOpen == (kind == "open"))
        let key = try vault.unlock(passphrase: vault.isOpen ? nil : Self.phrase, app: "vector")
        var engine = SyncEngine(state: SyncState(device: "C"), key: key, folder: folder)
        let problem = try engine.pull().problem
        #expect(problem == nil)
        let live = engine.state.fields.filter { $0.value[SyncEngine.deletedField] != .bool(true) }
        #expect(live.mapValues { $0.filter { $0.key != SyncEngine.deletedField } } == Self.expected)
        #expect(engine.state.fields["note/2"] == [SyncEngine.deletedField: .bool(true)])
        let notes = Notes()
        try engine.syncFiles(["photo-1.webp"], read: { _ in nil }, keep: notes.keepFile)
        #expect(notes.readFile("photo-1.webp") == Data("pixels".utf8))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYNC_VECTORS"] != nil)) func writes() throws {
        for kind in ["open", "locked"] {
            let root = URL(filePath: ProcessInfo.processInfo.environment["SYNC_VECTORS"]!).appending(path: "swift/\(kind)")
            try? FileManager.default.removeItem(at: root)
            let folder = SyncFileFolder(root: root)
            let (vault, key) = kind == "open" ? try SyncVault.createOpen(app: "vector") : try SyncVault.create(passphrase: Self.phrase, app: "vector", iterations: 1000)
            try vault.write(in: folder)
            let a = Notes(), b = Notes()
            var one = SyncEngine(state: SyncState(device: "A"), key: key, folder: folder), two = SyncEngine(state: SyncState(device: "B"), key: key, folder: folder)
            a["note/1"] = ["title": "Été", "text": .null, "stars": .number(4.5), "count": 1999, "done": .bool(true), "picture": "photo-1.webp"]
            a.add(picture: "photo-1.webp", Data("pixels".utf8))
            a.set("2", "Gone")
            _ = try one.run(a)
            _ = try two.run(b)
            b["note/1"]?["text"] = "From B"
            b["note/2"] = nil
            _ = try two.run(b)
            for number in 1...205 {
                a.set("3", "Edit \(number)")
                _ = try one.run(a)
            }
        }
    }
}
