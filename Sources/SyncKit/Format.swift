import CommonCrypto
import CryptoKit
import Foundation

/// Any JSON value. Sync carries fields without knowing them, so a field added by a newer
/// version of the app passes through an older one unharmed.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSONValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }
}

/// A hybrid logical clock: wall time, with a counter and the device to settle ties. Every device
/// orders any two changes the same way, so all of them end up agreeing.
public struct SyncClock: Codable, Equatable, Comparable, Sendable {
    public var ms: Int64
    public var n: Int
    public var d: String

    public init(ms: Int64 = 0, n: Int = 0, d: String = "") {
        self.ms = ms
        self.n = n
        self.d = d
    }

    public static func < (a: SyncClock, b: SyncClock) -> Bool {
        (a.ms, a.n, a.d) < (b.ms, b.n, b.d)
    }
}

/// One field of one record, set at one moment. `_deleted` is a field like any other.
public struct SyncOp: Codable, Equatable, Sendable {
    public var k: String
    public var id: String
    public var f: String
    public var v: JSONValue
    public var c: SyncClock

    public init(k: String, id: String, f: String, v: JSONValue, c: SyncClock) {
        self.k = k
        self.id = id
        self.f = f
        self.v = v
        self.c = c
    }
}

public struct SyncBatch: Codable, Equatable, Sendable {
    public var format = 1
    public var ops: [SyncOp]

    public init(ops: [SyncOp]) { self.ops = ops }
}

/// What stands in the way of a sync. An app words each case in its own languages.
public enum SyncProblem: Error, Equatable, Sendable {
    case offline
    /// Google wants the person to sign in again.
    case signedOut
    case wrongPassphrase
    /// The bucket's access key or secret.
    case wrongKey
    case notAllowed
    case noBucket
    /// This device's date is too far off.
    case clockOff
    /// No room left where the files are kept.
    case full
    /// Another device made the vault just now.
    case alreadyThere
    /// Sync files without the vault that opens them.
    case noVault
    case unreadableFile(String)
    /// Written by a later version of the app.
    case newerFormat
    case unexpected(Int, String)
}

/// `vault.json` at the top of the folder: how to get the key.
/// With a passphrase it holds no secret. Without one (`kdf` is `none`) it holds the key itself, and what keeps the
/// files private is who can open the folder: an app's own hidden folder in the person's Google Drive.
public struct SyncVault: Codable, Equatable, Sendable {
    public var format = 1
    public var kdf: String
    public var iterations: Int
    public var salt: String
    public var check: String
    public var key: String?

    public static let defaultIterations = 1_000_000
    public static let fileName = "vault.json"
    private static let derived = "pbkdf2-sha256", open = "none"

    /// Opens with the key in it, so there is nothing to type.
    public var isOpen: Bool { kdf == Self.open }

    /// A new vault, and the key it was made with. `app` is the app's short name: another app's vault doesn't open.
    public static func create(passphrase: String, app: String, iterations: Int = defaultIterations) throws -> (SyncVault, SymmetricKey) {
        let salt = random()
        return try make(app, kdf: derived, iterations, salt, try SyncCrypto.deriveKey(passphrase: passphrase, salt: salt, iterations: iterations))
    }

    public static func createOpen(app: String) throws -> (SyncVault, SymmetricKey) {
        try make(app, kdf: open, 0, random(), SymmetricKey(size: .bits256))
    }

    private static func random() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    private static func make(_ app: String, kdf: String, _ iterations: Int, _ salt: Data, _ key: SymmetricKey) throws -> (SyncVault, SymmetricKey) {
        let check = try SyncCrypto.seal(Data("\(app)-vault".utf8), key: key, name: "vault")
        return (SyncVault(kdf: kdf, iterations: iterations, salt: salt.base64EncodedString(), check: check.base64EncodedString(),
                          key: kdf == open ? key.withUnsafeBytes { Data($0) }.base64EncodedString() : nil), key)
    }

    /// The key, if this is the right passphrase. An open vault needs none.
    public func unlock(passphrase: String? = nil, app: String) throws -> SymmetricKey {
        guard format == 1, [Self.derived, Self.open].contains(kdf) else { throw SyncProblem.newerFormat }
        guard let salt = Data(base64Encoded: salt), let check = Data(base64Encoded: check) else { throw SyncProblem.unreadableFile(Self.fileName) }
        let key: SymmetricKey
        if isOpen {
            guard let data = self.key.flatMap({ Data(base64Encoded: $0) }), data.count == 32 else { throw SyncProblem.unreadableFile(Self.fileName) }
            key = SymmetricKey(data: data)
        } else {
            guard let passphrase else { throw SyncProblem.wrongPassphrase }
            key = try SyncCrypto.deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        }
        guard let text = try? SyncCrypto.open(check, key: key, name: "vault"), text == Data("\(app)-vault".utf8) else { throw SyncProblem.wrongPassphrase }
        return key
    }

    /// What's in the folder, nil when there is none yet.
    public static func read(in folder: any SyncFolder) throws -> SyncVault? {
        guard let data = try folder.read(fileName) else { return nil }
        guard let vault = try? JSONDecoder().decode(SyncVault.self, from: data) else { throw SyncProblem.unreadableFile(fileName) }
        return vault
    }

    /// Throws `alreadyThere` when another device was first.
    public func write(in folder: any SyncFolder) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try folder.writeNew(try encoder.encode(self), to: Self.fileName)
    }
}

/// AES-256-GCM on every file. The file's own path is bound in, so a file can't be swapped for
/// another without failing. Details in docs/FORMAT.md, which AndroidLib follows too.
public enum SyncCrypto {
    static let magic = Data("TMB1".utf8)
    /// Text is padded to this, so a file's size says little about what changed.
    static let block = 1024

    public static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        // Accents can be typed in different ways on different devices.
        let password = Data(passphrase.precomposedStringWithCanonicalMapping.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     passwordBytes.bindMemory(to: CChar.self).baseAddress, password.count,
                                     saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &derived, derived.count)
            }
        }
        guard status == kCCSuccess else { throw SyncProblem.unreadableFile("key") }
        return SymmetricKey(data: derived)
    }

    public static func seal(_ plain: Data, key: SymmetricKey, name: String) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, authenticating: Data(name.utf8))
        return magic + Data(box.nonce) + box.ciphertext + box.tag
    }

    public static func open(_ sealed: Data, key: SymmetricKey, name: String) throws -> Data {
        guard sealed.count >= magic.count + 12 + 16, sealed.prefix(magic.count) == magic else { throw SyncProblem.unreadableFile(name) }
        let bytes = sealed.dropFirst(magic.count)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: bytes.prefix(12)),
                                        ciphertext: bytes.dropFirst(12).dropLast(16), tag: bytes.suffix(16))
        return try AES.GCM.open(box, using: key, authenticating: Data(name.utf8))
    }

    /// Spaces after the JSON, which any JSON reader skips.
    static func padded(_ text: Data) -> Data {
        let extra = (block - text.count % block) % block
        return text + Data(repeating: 0x20, count: extra)
    }
}