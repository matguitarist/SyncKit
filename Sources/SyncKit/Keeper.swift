import AuthenticationServices
import CryptoKit
import FileKit
import Foundation
import Observation

/// Runs sync for an app: remembers where its files are, syncs when something changed and now and then, off the main
/// thread. It says nothing in words: the app does.
@MainActor
@Observable
public final class SyncKeeper {
    public enum Status: Equatable, Sendable {
        case off, syncing, upToDate(Date)
        /// Can't be reached for now. Changes stay here and leave later.
        case waiting
        /// The Keychain is locked: the key is there, sync waits for it.
        case waitingForKeychain
        /// It can't go on without the person: `signedOut`, `wrongPassphrase`, `newerFormat`…
        case stopped(SyncProblem)
    }

    public enum Place: Equatable, Sendable {
        case drive
        case bucket(SyncBucketKey)
        case folder(URL)
    }

    /// A bucket or a folder that answered, and waits for its passphrase: a new one, or the one it already has.
    public enum Setup: Equatable, Sendable {
        case new(Place)
        case join(Place)

        public var place: Place { switch self { case .new(let place), .join(let place): place } }
    }

    public struct Configuration: Sendable {
        /// The app's short name: what its vaults are made for, and its folder in Drive.
        public var app: String
        public var driveFolder: String
        /// Nil hides Google Drive: there is no client for it yet.
        public var googleClient: String?
        public var keychain: Keychain
        /// Where what sync remembers is kept. Never in a backup, and never on another device.
        public var folder: URL
        public var iterations = SyncVault.defaultIterations

        public init(app: String, driveFolder: String? = nil, googleClient: String?, keychain: Keychain, folder: URL) {
            self.app = app
            self.driveFolder = driveFolder ?? app
            self.googleClient = googleClient
            self.keychain = keychain
            self.folder = folder
        }
    }

    public static let shortestPassphrase = 10

    public private(set) var status = Status.off
    public private(set) var place: Place?
    public private(set) var setup: Setup?
    /// What went wrong turning sync on.
    public private(set) var problem: SyncProblem?
    public private(set) var isWorking = false
    public var isOn: Bool { place != nil }
    public var canUseDrive: Bool { google != nil }

    /// Another device's changes are in the store.
    @ObservationIgnored public var onArrival: () -> Void = {}

    @ObservationIgnored private let configuration: Configuration
    @ObservationIgnored private let store: any SyncStore
    @ObservationIgnored private let google: GoogleAccount?
    @ObservationIgnored private let open: @Sendable (Place) -> any SyncFolder
    @ObservationIgnored private var engine: SyncEngine?
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var runAgain = false
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var repeating: Task<Void, Never>?

    /// Where it was, saved beside the state. The bucket's key and the vault's are in the Keychain.
    private struct Saved: Codable {
        var device: String
        var kind: String
        var bookmark: Data?
        var vault: SyncVault
    }

    private static let keyAccount = "sync-key", bucketAccount = "sync-bucket"

    public convenience init(_ configuration: Configuration, store: any SyncStore) {
        let google = configuration.googleClient.map { GoogleAccount(clientID: $0, keychain: configuration.keychain) }
        self.init(configuration, store: store, google: google) { [prefix = configuration.driveFolder] place in
            switch place {
            case .drive: SyncDrive(prefix: prefix) { isRefused in
                guard let google else { throw SyncProblem.signedOut }
                return try google.token(isRefused: isRefused)
            }
            case .bucket(let key): SyncBucket(key: key)
            case .folder(let url): SyncFileFolder(root: url)
            }
        }
    }

    /// `open` stands in for the network in an app's tests, with `startDrive()` for the sign-in.
    public init(_ configuration: Configuration, store: any SyncStore, google: GoogleAccount?, open: @escaping @Sendable (Place) -> any SyncFolder) {
        self.configuration = configuration
        self.store = store
        self.google = google
        self.open = open
        resume()
    }

    // MARK: Turning it on

    /// Signs in to Google and starts: there is nothing else to ask. A Drive that already has the app's files is joined.
    public func useDrive(from window: ASPresentationAnchor?) async {
        guard let google else { return }
        await working {
            guard try await google.signIn(from: window) else { return }
            try await self.startDrive()
        }
    }

    /// What comes after signing in.
    public func startDrive() async throws {
        // Signed in again: everything else is as it was.
        if place == .drive, engine != nil { return await sync() }
        let folder = open(.drive), app = configuration.app
        let (vault, key) = try await Task.detached { () -> (SyncVault, SymmetricKey) in
            for _ in 0..<2 {
                try folder.refresh()
                if let vault = try SyncVault.read(in: folder) { return (vault, try vault.unlock(app: app)) }
                if try !folder.list("devices").isEmpty { throw SyncProblem.noVault }
                let made = try SyncVault.createOpen(app: app)
                // Another device may be first: then its vault is the one.
                do { try made.0.write(in: folder); return made } catch SyncProblem.alreadyThere { continue }
            }
            throw SyncProblem.alreadyThere
        }.value
        try begin(.drive, vault, key)
    }

    /// Looks at a bucket or a folder, and says in `setup` whether its passphrase is to be chosen or typed.
    public func check(_ place: Place) async {
        if case .bucket(let key) = place, !key.isUsable { problem = .wrongKey; return }
        await working {
            let folder = self.open(place)
            let hasVault = try await Task.detached { () -> Bool in
                if try SyncVault.read(in: folder) != nil { return true }
                if try !folder.list("devices").isEmpty { throw SyncProblem.noVault }
                return false
            }.value
            self.setup = hasVault ? .join(place) : .new(place)
        }
    }

    public func finish(passphrase: String) async {
        guard let setup else { return }
        await working {
            let folder = self.open(setup.place), app = self.configuration.app, iterations = self.configuration.iterations
            let (vault, key) = try await Task.detached { () -> (SyncVault, SymmetricKey) in
                if case .join = setup {
                    guard let vault = try SyncVault.read(in: folder) else { throw SyncProblem.noVault }
                    return (vault, try vault.unlock(passphrase: passphrase, app: app))
                }
                let made = try SyncVault.create(passphrase: passphrase, app: app, iterations: iterations)
                try made.0.write(in: folder)
                return made
            }.value
            try self.begin(setup.place, vault, key)
        }
        // Another device chose the passphrase just now: it's asked for instead.
        if problem == .alreadyThere { self.setup = .join(setup.place) }
    }

    public func cancelSetup() {
        setup = nil
        problem = nil
    }

    private func working(_ work: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        problem = nil
        defer { isWorking = false }
        do { try await work() } catch { problem = Self.problem(error) }
    }

    private static func problem(_ error: any Error) -> SyncProblem {
        if let error = error as? SyncProblem { return error }
        return (error as? Keychain.Failure)?.isLocked == true ? .offline : .unexpected((error as NSError).code, (error as NSError).domain)
    }

    private func begin(_ place: Place, _ vault: SyncVault, _ key: SymmetricKey) throws {
        var saved = Saved(device: UUID().uuidString, kind: "drive", vault: vault)
        try configuration.keychain.set(key.withUnsafeBytes { Data($0) }, for: Self.keyAccount)
        switch place {
        case .drive: break
        case .bucket(let bucket):
            saved.kind = "bucket"
            try configuration.keychain.set(bucket.text, for: Self.bucketAccount)
        case .folder(let url):
            saved.kind = "folder"
            #if os(macOS)
            saved.bookmark = try url.bookmarkData(options: .withSecurityScope)
            #else
            saved.bookmark = try url.bookmarkData()
            #endif
        }
        try FileManager.default.createDirectory(at: configuration.folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: savedURL, options: .atomic)
        setup = nil
        start(place, saved, key)
    }

    /// Nothing is removed, here or there. Turned on again in the same place, it goes on from where it was.
    public func turnOff() {
        soon?.cancel()
        repeating?.cancel()
        try? configuration.keychain.remove(Self.keyAccount)
        try? configuration.keychain.remove(Self.bucketAccount)
        google?.signOut()
        try? FileManager.default.removeItem(at: savedURL)
        engine = nil
        place = nil
        status = .off
    }

    // MARK: Going on

    private var savedURL: URL { configuration.folder.appending(path: "sync.json") }

    /// One for each vault, so nothing is sent again after turning it off and on.
    private func stateURL(_ vault: SyncVault) -> URL {
        let name = SHA256.hash(data: Data(vault.salt.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return configuration.folder.appending(path: "sync-\(name).json")
    }

    private func resume() {
        guard let data = try? Data(contentsOf: savedURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        do {
            let place: Place
            switch saved.kind {
            case "bucket":
                guard let key = try configuration.keychain.readString(for: Self.bucketAccount).flatMap(SyncBucketKey.init(text:)) else { return }
                place = .bucket(key)
            case "folder":
                guard let url = Self.folder(saved.bookmark) else { return }
                place = .folder(url)
            default: place = .drive
            }
            self.place = place
            guard let key = try configuration.keychain.readData(for: Self.keyAccount) else {
                status = .stopped(place == .drive ? .signedOut : .wrongPassphrase)
                return
            }
            start(place, saved, SymmetricKey(data: key))
        } catch {
            status = .waitingForKeychain
        }
    }

    private static func folder(_ bookmark: Data?) -> URL? {
        guard let bookmark else { return nil }
        var isStale = false
        #if os(macOS)
        let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
        #else
        let url = try? URL(resolvingBookmarkData: bookmark, relativeTo: nil, bookmarkDataIsStale: &isStale)
        #endif
        _ = url?.startAccessingSecurityScopedResource()
        return url
    }

    private func start(_ place: Place, _ saved: Saved, _ key: SymmetricKey) {
        let state = (try? Data(contentsOf: stateURL(saved.vault))).flatMap { try? JSONDecoder().decode(SyncState.self, from: $0) }
        engine = SyncEngine(state: state ?? SyncState(device: saved.device), key: key, folder: open(place))
        vault = saved.vault
        self.place = place
        status = .syncing
        syncNow()
        setActive(isActive)
    }

    @ObservationIgnored private var vault: SyncVault?

    /// In front, it asks every 30 seconds: nothing tells it that another device changed something. Behind, every 5 minutes.
    public func setActive(_ active: Bool) {
        isActive = active
        repeating?.cancel()
        if status == .waitingForKeychain, active { resume() }
        guard engine != nil else { return }
        if active { syncNow() }
        repeating = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(active ? 30 : 300))
                if !Task.isCancelled { self?.syncNow() }
            }
        }
    }

    /// Something changed here. It waits a moment: changes often come in a run.
    public func changed() {
        guard engine != nil else { return }
        soon?.cancel()
        soon = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.syncNow() }
        }
    }

    public func syncNow() {
        if status == .waitingForKeychain { return resume() }
        Task { await sync() }
    }

    public func sync() async {
        guard let engine, let vault else { return }
        guard !isRunning else {
            runAgain = true
            return
        }
        isRunning = true
        if case .upToDate = status {} else { status = .syncing }
        let store = store, url = stateURL(vault)
        let outcome = await Task.detached { () -> Result<(SyncEngine, SyncProblem?, Bool), any Error> in
            Result {
                var engine = engine
                let before = engine.state
                guard let there = try engine.vault() else { throw SyncProblem.noVault }
                // Someone started over in this place.
                guard there.salt == vault.salt else { throw SyncProblem.wrongPassphrase }
                let problem = try engine.run(store)
                if engine.state != before { try JSONEncoder().encode(engine.state).write(to: url, options: .atomic) }
                return (engine, problem, engine.state.applied != before.applied)
            }
        }.value
        isRunning = false
        // Turned off, or on somewhere else, meanwhile.
        guard self.engine != nil, self.vault == vault else { return }
        switch outcome {
        case .success(let (engine, problem, hasArrived)):
            self.engine = engine
            status = problem.map(Status.stopped) ?? .upToDate(.now)
            if hasArrived { onArrival() }
        case .failure(let error):
            let problem = Self.problem(error)
            status = problem == .offline ? .waiting : .stopped(problem)
        }
        if runAgain {
            runAgain = false
            syncNow()
        }
    }
}
