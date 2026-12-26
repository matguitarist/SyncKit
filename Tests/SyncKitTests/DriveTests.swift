import CryptoKit
import FileKit
import Foundation
import Testing
@testable import SyncKit

@Suite struct DriveTests {
    @Test func filesGoInComeBackAndLeave() throws {
        let drive = FakeDrive(), folder = drive.folder()
        #expect(try folder.list("devices").isEmpty)
        #expect(try folder.read("vault.json") == nil)
        let odd = Data([0, 13, 10, 13, 10, 45, 45, 255])
        try folder.write(odd, to: "devices/A/0000000001.batch")
        try folder.write(Data("b".utf8), to: "devices/B/0000000001.batch")
        #expect(Set(try folder.list("devices")) == ["A", "B"])
        #expect(try folder.list("devices/A") == ["0000000001.batch"])
        let other = drive.folder()
        #expect(try other.read("devices/A/0000000001.batch") == odd)
        try other.write(Data("again".utf8), to: "devices/A/0000000001.batch")
        #expect(drive.files.count == 2)
        #expect(try folder.read("devices/A/0000000001.batch") == Data("again".utf8))
        try folder.delete("devices/A/0000000001.batch")
        try folder.delete("devices/A/never-there")
        #expect(drive.files.map(\.name) == ["app/devices/B/0000000001.batch"])
    }

    @Test func appsInOneProjectDontSeeEachOther() throws {
        let drive = FakeDrive()
        try drive.folder("one").write(Data(), to: "devices/A/0000000001.batch")
        #expect(try drive.folder("one-debug").list("devices").isEmpty)
    }

    @Test func manyFilesListAcrossPages() throws {
        let drive = FakeDrive()
        drive.pageSize = 3
        for number in 1...8 { drive.put("app/devices/A/\(number).batch", Data()) }
        #expect(try drive.folder().list("devices/A").count == 8)
    }

    @Test func twoVaultsAtOnceEndAsOne() throws {
        let drive = FakeDrive()
        drive.beforeCreate = { drive.put("app/vault.json", Data("first".utf8)) }
        #expect(throws: SyncProblem.alreadyThere) { try drive.folder().writeNew(Data("second".utf8), to: "vault.json") }
        #expect(drive.files.map(\.data) == [Data("first".utf8)])
        #expect(throws: SyncProblem.alreadyThere) { try drive.folder().writeNew(Data("third".utf8), to: "vault.json") }
        // Should both stay for a moment, every device reads the first one made.
        drive.put("app/vault.json", Data("late".utf8))
        #expect(try drive.folder().read("vault.json") == Data("first".utf8))
    }

    @Test func aRefusedTokenIsAskedForOnce() throws {
        let drive = FakeDrive()
        let refused = SyncDrive(prefix: "app", token: { _ in "bad" }, send: { drive.answer($0) })
        #expect(throws: SyncProblem.signedOut) { try refused.refresh() }
        #expect(drive.requests == 2)
    }

    @Test func whatGoogleSaysIsUnderstood() {
        func problem(_ status: Int, _ reason: String) -> SyncProblem {
            SyncDrive.problem(status: status, body: Data(#"{"error":{"code":\#(status),"errors":[{"reason":"\#(reason)"}]}}"#.utf8))
        }
        #expect(problem(403, "storageQuotaExceeded") == .full)
        #expect(problem(403, "userRateLimitExceeded") == .offline)
        #expect(problem(403, "insufficientPermissions") == .notAllowed)
        #expect(SyncDrive.problem(status: 503, body: Data()) == .offline)
    }

    @Test func signingInAsksForTheHiddenFolderOnly() throws {
        let account = GoogleAccount(clientID: "123-abc.apps.googleusercontent.com", keychain: .inMemory(service: UUID().uuidString))
        #expect(account.scheme == "com.googleusercontent.apps.123-abc")
        let page = try #require(account.signInPage(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "s")?.absoluteString)
        #expect(page.contains("drive.appdata") && !page.contains("drive.file"))
        // The example of RFC 7636.
        #expect(page.contains("code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"))
        func back(_ query: String) throws -> URL { try #require(URL(string: "\(account.scheme):/oauth2redirect?\(query)")) }
        #expect(try GoogleAccount.code(in: back("state=s&code=4/x"), state: "s") == "4/x")
        #expect(try GoogleAccount.code(in: back("state=s&error=access_denied"), state: "s") == nil)
        #expect(throws: SyncProblem.unexpected(0, "state")) { try GoogleAccount.code(in: back("state=other&code=4/x"), state: "s") }
        #expect(throws: SyncProblem.signedOut) { try account.token(isRefused: false) }
    }
}

@Suite struct SignInTests {
    /// As the browser does, on a thread of its own, with the app waiting on the main one.
    @MainActor @Test func theAnswerComesOnAnotherThread() async throws {
        let page = try #require(URL(string: "com.example:/oauth2redirect?code=1"))
        let back = try await withCheckedThrowingContinuation { answer in
            let finish = GoogleAccount.finish(answer)
            DispatchQueue.global().async { finish(page, nil) }
        }
        #expect(back == page)
        await #expect(throws: SyncProblem.signedOut) {
            _ = try await withCheckedThrowingContinuation { answer in
                let finish = GoogleAccount.finish(answer)
                DispatchQueue.global().async { finish(nil, nil) }
            }
        }
    }
}

@MainActor
@Suite struct KeeperTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "SyncKitTests-\(UUID().uuidString)")
    private let keychain = Keychain.inMemory(service: UUID().uuidString)
    private let bucket = SyncKeeper.Place.bucket(SyncBucketKey(endpoint: "https://storage.example.com", bucket: "b", accessKey: "a", secret: "s"))

    private func keeper(_ notes: Notes, _ name: String = "a", _ open: @escaping @Sendable (SyncKeeper.Place) -> any SyncFolder) -> SyncKeeper {
        var configuration = SyncKeeper.Configuration(app: "app", googleClient: "id", keychain: .inMemory(service: keychain.service + name), folder: folder.appending(path: name))
        configuration.iterations = 1000
        return SyncKeeper(configuration, store: notes, google: GoogleAccount(clientID: "id", keychain: configuration.keychain), open: open)
    }

    private func settled(_ keeper: SyncKeeper) async {
        await keeper.sync()
        for _ in 0..<200 where keeper.status == .syncing { try? await Task.sleep(for: .milliseconds(10)) }
        await keeper.sync()
    }

    private func isUpToDate(_ keeper: SyncKeeper) -> Bool { if case .upToDate = keeper.status { true } else { false } }

    @Test func driveNeedsNothingTyped() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let drive = FakeDrive(), first = Notes(), second = Notes()
        first.set("1", "From the phone")
        second.set("2", "From the Mac")
        let a = keeper(first) { _ in drive.folder() }, b = keeper(second, "b") { _ in drive.folder() }
        try await a.startDrive()
        await settled(a)
        try await b.startDrive()
        await settled(b)
        await settled(a)
        #expect(isUpToDate(a) && isUpToDate(b))
        #expect(first.titles == ["From the Mac", "From the phone"] && second.titles == first.titles)
        #expect(drive.files.count { $0.name == "app/vault.json" } == 1)
        // Opened again later, it goes on by itself.
        let again = keeper(first) { _ in drive.folder() }
        #expect(again.place == .drive)
        let count = drive.files.count
        await settled(again)
        #expect(isUpToDate(again) && drive.files.count == count && first.joins == 0)
    }

    @Test func aBucketAsksForItsPassphrase() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = MemoryFolder(), first = Notes(), second = Notes()
        first.set("1", "One")
        let a = keeper(first) { _ in place }, b = keeper(second, "b") { _ in place }
        await a.check(bucket)
        #expect(a.setup == .new(bucket))
        await a.finish(passphrase: "long enough")
        await settled(a)
        #expect(isUpToDate(a) && a.setup == nil)
        await b.check(bucket)
        #expect(b.setup == .join(bucket))
        await b.finish(passphrase: "not this one")
        #expect(b.problem == .wrongPassphrase && !b.isOn)
        await b.finish(passphrase: "long enough")
        await settled(b)
        #expect(second.titles == ["One"])

        place.isOffline = true
        await b.sync()
        #expect(b.status == .waiting)
        place.isOffline = false
        b.turnOff()
        #expect(b.status == .off && second.titles == ["One"] && place.files["vault.json"] != nil)
    }

    @Test func aPlaceStartedOverStopsInsteadOfMixing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = MemoryFolder(), notes = Notes()
        notes.set("1", "One")
        let a = keeper(notes) { _ in place }
        await a.check(bucket)
        await a.finish(passphrase: "long enough")
        await settled(a)
        place.files = [:]
        await a.sync()
        #expect(a.status == .stopped(.noVault))
        try SyncVault.create(passphrase: "another one", app: "app", iterations: 1000).0.write(in: place)
        await a.sync()
        #expect(a.status == .stopped(.wrongPassphrase))
        #expect(place.files.count == 1 && notes.titles == ["One"])
    }
}
