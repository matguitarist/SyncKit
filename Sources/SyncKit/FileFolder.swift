import Foundation

/// A folder on disk, wherever a sync service keeps it. Writes are whole files, and only ever
/// this device's own, so services don't see conflicts.
public struct SyncFileFolder: SyncFolder {
    public let root: URL

    public init(root: URL) { self.root = root }

    private func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    private func coordinated<T>(_ url: URL, writing: Bool = false, _ work: (URL) throws -> T) throws -> T {
        var failure: NSError?
        var result: Result<T, Error>?
        let coordinator = NSFileCoordinator()
        if writing {
            coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &failure) { url in
                result = Result { try work(url) }
            }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &failure) { url in
                result = Result { try work(url) }
            }
        }
        if let failure { throw failure }
        guard let result else { throw SyncProblem.unreadableFile(url.lastPathComponent) }
        return try result.get()
    }

    public func list(_ path: String) throws -> [String] {
        let folder = url(path)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).compactMap { name in
            // iCloud Drive shows a file that hasn't come down yet as ".name.icloud".
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                let real = String(name.dropFirst().dropLast(".icloud".count))
                try? FileManager.default.startDownloadingUbiquitousItem(at: folder.appendingPathComponent(real))
                return nil
            }
            return name.hasPrefix(".") ? nil : name
        }
    }

    /// iCloud Drive knows of the file, but it isn't on this device yet.
    public func isWaitingToDownload(_ path: String) -> Bool {
        let file = url(path)
        let stub = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).icloud")
        return FileManager.default.fileExists(atPath: stub.path)
    }

    public func read(_ path: String) throws -> Data? {
        let file = url(path)
        guard FileManager.default.fileExists(atPath: file.path) else {
            if isWaitingToDownload(path) { try? FileManager.default.startDownloadingUbiquitousItem(at: file) }
            return nil
        }
        return try coordinated(file) { try Data(contentsOf: $0) }
    }

    public func write(_ data: Data, to path: String) throws {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try coordinated(file, writing: true) { try data.write(to: $0, options: .atomic) }
    }

    public func delete(_ path: String) throws {
        let file = url(path)
        try coordinated(file, writing: true) { try FileManager.default.removeItem(at: $0) }
    }
}