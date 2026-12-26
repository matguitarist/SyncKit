import CryptoKit
import Foundation
import Testing
@testable import SyncKit

private final class Device {
    let notes = Notes()
    var engine: SyncEngine
    init(_ name: String, _ folder: any SyncFolder, _ key: SymmetricKey) {
        engine = SyncEngine(state: SyncState(device: name), key: key, folder: folder)
    }
    @discardableResult func sync() throws -> SyncProblem? { try engine.run(notes) }
}

@Suite struct EngineTests {
    private let key = SymmetricKey(size: .bits256)
    private let folder = MemoryFolder()
    private func pair() -> (Device, Device) { (Device("A", folder, key), Device("B", folder, key)) }

    @Test func editsToDifferentFieldsBothSurvive() throws {
        let (a, b) = pair()
        a.notes.set("1", "Plan")
        try a.sync(); try b.sync()
        #expect(b.notes.titles == ["Plan"])
        a.notes["note/1"]?["title"] = "Plan the trip"
        b.notes["note/1"]?["text"] = "Book trains"
        try a.sync(); try b.sync(); try a.sync()
        #expect(a.notes["note/1"] == ["title": "Plan the trip", "text": "Book trains"])
        #expect(b.notes["note/1"] == a.notes["note/1"])
    }

    @Test func theSameFieldEndsTheSameEverywhere() throws {
        let (a, b) = pair()
        a.notes.set("1", "Start")
        try a.sync(); try b.sync()
        a.notes["note/1"]?["title"] = "From A"
        b.notes["note/1"]?["title"] = "From B"
        try a.sync(); try b.sync(); try a.sync(); try b.sync()
        #expect(a.notes.titles == b.notes.titles)
        #expect(a.engine.state.clocks == b.engine.state.clocks)
    }

    @Test func aDeletedRecordStaysGoneAndCanComeBack() throws {
        let (a, b) = pair()
        a.notes.set("1", "Gone soon", text: "words")
        try a.sync(); try b.sync()
        let saved = a.notes["note/1"]
        a.notes["note/1"] = nil
        try a.sync(); try b.sync(); try a.sync()
        #expect(a.notes.titles.isEmpty && b.notes.titles.isEmpty)
        #expect(b.engine.state.fields["note/1"] == [SyncEngine.deletedField: .bool(true)], "none of its words are kept")
        a.notes["note/1"] = saved
        try a.sync(); try b.sync()
        #expect(b.notes["note/1"] == saved)
    }

    @Test func syncingAgainWritesNothing() throws {
        let (a, b) = pair()
        a.notes.set("1", "Once")
        for _ in 0..<3 { try a.sync(); try b.sync() }
        #expect(folder.files.count == 1)
    }

    @Test func aFirstSyncJoinsBeforeItSaysAnything() throws {
        let (a, b) = pair()
        a.notes.set("1", "New")
        try a.sync()
        b.notes.set("1", "Old")
        try b.sync(); try a.sync()
        #expect(b.notes.joins == 1)
        #expect(a.notes.titles == ["New"] && b.notes.titles == ["New"])
        try b.sync()
        #expect(b.notes.joins == 1)
        #expect(a.notes.joins == 0, "there was nothing to join")
    }

    @Test func aFirstSyncThatCantReadEverythingChangesNothing() throws {
        let (a, b) = pair()
        a.notes.set("1", "New")
        try a.sync()
        let name = try #require(folder.files.keys.first), good = folder.files[name]
        folder.files[name] = Data("nonsense".utf8)
        b.notes.set("2", "Mine")
        #expect(throws: SyncProblem.unreadableFile(name)) { try b.sync() }
        #expect(b.notes.titles == ["Mine"] && folder.files.count == 1)
        folder.files[name] = good
        try b.sync()
        #expect(b.notes.titles == ["Mine", "New"])
    }

    @Test func aDamagedOrSwappedFileIsReportedAndLosesNothing() throws {
        let (a, b) = pair()
        a.notes.set("1", "One")
        try a.sync(); try b.sync()
        a.notes.set("2", "Two")
        try a.sync()
        a.notes.set("3", "Three")
        try a.sync()
        let names = folder.files.keys.filter { $0.hasPrefix("devices/A") }.sorted()
        (folder.files[names[1]], folder.files[names[2]]) = (folder.files[names[2]], folder.files[names[1]])
        #expect(try b.sync() == .unreadableFile(names[1]))
        #expect(b.notes.titles == ["One"])
        (folder.files[names[1]], folder.files[names[2]]) = (folder.files[names[2]], folder.files[names[1]])
        #expect(try b.sync() == nil)
        #expect(b.notes.titles == ["One", "Three", "Two"])
    }

    @Test func aFileStillOnItsWayIsTakenLaterAndInOrder() throws {
        let (a, b) = pair()
        a.notes.set("1", "One")
        try a.sync(); try b.sync()
        a.notes.set("2", "Two")
        try a.sync()
        a.notes.set("3", "Three")
        try a.sync()
        folder.hidden = ["devices/A/0000000002.batch"]
        try b.sync()
        #expect(b.notes.titles == ["One"])
        folder.hidden = []
        try b.sync()
        #expect(b.notes.titles == ["One", "Three", "Two"])
    }

    @Test func aDeviceJoiningLateGetsEverythingThroughASnapshot() throws {
        let (a, b) = pair()
        for number in 0...(SyncEngine.snapshotEvery + 5) {
            a.notes.set("\(number)", "Note \(number)")
            try a.sync()
        }
        #expect(folder.files.count < 20)
        try b.sync()
        #expect(b.notes.titles.count == SyncEngine.snapshotEvery + 6)
    }

    @Test func whatCantBeKeptYetComesAgainAndIsNotDeleted() throws {
        let (a, b) = pair()
        b.notes.set("0", "Mine")
        try b.sync(); try a.sync()
        a.notes["later/1"] = ["note": "2"]
        try a.sync(); try b.sync(); try b.sync(); try a.sync()
        #expect(b.engine.state.held == ["later/1"])
        #expect(b.notes["later/1"] == nil && a.notes["later/1"] != nil)
        a.notes.set("2", "Here now")
        try a.sync(); try b.sync(); try b.sync()
        #expect(b.notes["later/1"] == ["note": "2"])
        #expect(b.engine.state.held.isEmpty)
    }

    @Test func whatsTypedDuringASyncStays() throws {
        let (a, b) = pair()
        a.notes.set("1", "Start")
        try a.sync(); try b.sync()
        a.notes["note/1"]?["title"] = "From A"
        try a.sync()
        b.notes.meanwhile = { [notes = b.notes] in notes["note/1"]?["title"] = "Typed" }
        try b.sync()
        b.notes.meanwhile = nil
        #expect(b.notes.titles == ["Typed"])
        try b.sync(); try a.sync()
        #expect(a.notes.titles == ["Typed"])
    }

    @Test func aFieldFromANewerVersionPassesThrough() throws {
        let (a, b) = pair()
        a.notes.set("1", "Shared")
        a.notes["note/1"]?["stars"] = 5
        try a.sync(); try b.sync()
        // This version doesn't know stars.
        b.notes["note/1"] = ["title": "Edited", "text": .null]
        try b.sync(); try a.sync()
        #expect(a.notes["note/1"]?["stars"] == 5 && a.notes["note/1"]?["title"] == "Edited")
    }

    @Test func aFileWrittenButNotRememberedKeepsItsNumber() throws {
        let (a, _) = pair()
        a.notes.set("1", "One")
        try a.sync()
        let before = a.engine.state
        a.notes.set("2", "Two")
        try a.sync()
        a.engine.state = before
        try a.sync()
        #expect(folder.files.count == 3)
    }

    @Test func aPictureGoesOnceAndArrives() throws {
        let (a, b) = pair()
        a.notes["note/1"] = ["title": "Seen", "picture": "photo-1.webp"]
        a.notes.add(picture: "photo-1.webp", Data("pixels".utf8))
        try a.sync(); try b.sync()
        #expect(b.notes.readFile("photo-1.webp") == Data("pixels".utf8))
        let sealed = try #require(folder.files["files/photo-1.webp.sealed"])
        #expect(!sealed.contains(Data("pixels".utf8)))
        try b.sync(); try a.sync()
        #expect(folder.files["files/photo-1.webp.sealed"] == sealed)
    }

    @Test func vaultsOpenOnlyForTheirOwn() throws {
        let (vault, key) = try SyncVault.create(passphrase: "café horse battery", app: "app", iterations: 1000)
        #expect(try vault.unlock(passphrase: "cafe\u{301} horse battery", app: "app") == key, "an accent typed another way")
        #expect(throws: SyncProblem.wrongPassphrase) { try vault.unlock(passphrase: "wrong", app: "app") }
        #expect(throws: SyncProblem.wrongPassphrase) { try vault.unlock(passphrase: "café horse battery", app: "other") }
        #expect(vault.key == nil && !vault.isOpen)
        let (open, own) = try SyncVault.createOpen(app: "app")
        #expect(open.isOpen)
        #expect(try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(open)).unlock(app: "app") == own)
        var later = open
        later.kdf = "argon2"
        #expect(throws: SyncProblem.newerFormat) { try later.unlock(app: "app") }
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
}