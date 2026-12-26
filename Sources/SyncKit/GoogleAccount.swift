import AuthenticationServices
import CryptoKit
import FileKit
import Foundation

/// Access to the app's hidden Drive folder. The person signs in on Google's own page, in their browser: the app sees
/// neither their password nor their address. What it keeps is a token, in the Keychain.
public final class GoogleAccount: @unchecked Sendable {
    private static let account = "google"

    /// An "iOS" client made in Google Cloud, which the Mac uses too: `123-abc.apps.googleusercontent.com`. It isn't a secret.
    public let clientID: String
    private let keychain: Keychain
    private let lock = NSLock()
    private var access: (token: String, until: Date)?

    public init(clientID: String, keychain: Keychain) {
        self.clientID = clientID
        self.keychain = keychain
    }

    /// The client's name back to front, which is where Google sends the browser back to.
    var scheme: String { clientID.split(separator: ".").reversed().joined(separator: ".") }
    private var redirect: String { "\(scheme):/oauth2redirect" }

    public var isSignedIn: Bool { keychain.contains(Self.account) }

    public func signOut() {
        lock.withLock { access = nil }
        try? keychain.remove(Self.account)
    }

    /// False when the person closed the page.
    @MainActor
    public func signIn(from window: ASPresentationAnchor?) async throws -> Bool {
        let verifier = Self.random(), state = Self.random()
        guard let page = signInPage(verifier: verifier, state: state) else { throw SyncProblem.unexpected(0, "client") }
        let anchor = Anchor(window)
        let back: URL
        do {
            back = try await withCheckedThrowingContinuation { answer in
                let session = ASWebAuthenticationSession(url: page, callbackURLScheme: scheme, completionHandler: Self.finish(answer))
                session.presentationContextProvider = anchor
                anchor.session = session
                session.start()
            }
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            return false
        }
        anchor.session = nil
        guard let code = try Self.code(in: back, state: state) else { return false }
        try await Task.detached { [self] in
            _ = try exchange(["grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": redirect])
        }.value
        return true
    }

    /// The browser answers on a thread of its own. Written inside `signIn`, this would belong to the main one and stop the app.
    nonisolated static func finish(_ answer: CheckedContinuation<URL, any Error>) -> @Sendable (URL?, (any Error)?) -> Void {
        { url, error in
            if let url { answer.resume(returning: url) } else { answer.resume(throwing: error ?? SyncProblem.signedOut) }
        }
    }

    func signInPage(verifier: String, state: String) -> URL? {
        URL(string: "https://accounts.google.com/o/oauth2/v2/auth")?.appending(queryItems: [
            URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "scope", value: SyncDrive.scope),
            URLQueryItem(name: "code_challenge", value: Self.challenge(verifier)), URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ])
    }

    /// Nil when the person said no. An answer to a question that wasn't ours is refused.
    static func code(in back: URL, state: String) throws -> String? {
        let items = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == state else { throw SyncProblem.unexpected(0, "state") }
        if value("error") == "access_denied" { return nil }
        guard let code = value("code") else { throw SyncProblem.unexpected(0, value("error") ?? "code") }
        return code
    }

    static func challenge(_ verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }
    private static func random() -> String { base64URL(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) }
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// For `SyncDrive`. Waits for the network, so never on the main thread.
    public func token(isRefused: Bool) throws -> String {
        if !isRefused, let access = lock.withLock({ access }), access.until > .now { return access.token }
        guard let refresh = try keychain.readString(for: Self.account) else { throw SyncProblem.signedOut }
        return try exchange(["grant_type": "refresh_token", "refresh_token": refresh])
    }

    private struct Answer: Decodable {
        var access_token: String?
        var refresh_token: String?
        var expires_in: Double?
        var error: String?
    }

    private func exchange(_ fields: [String: String]) throws -> String {
        guard let url = URL(string: "https://oauth2.googleapis.com/token") else { throw SyncProblem.unexpected(0, "token") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.merging(["client_id": clientID]) { a, _ in a }.map { "\($0)=\(SigV4.encode($1, slash: true))" }.joined(separator: "&").utf8)
        let (data, response) = try Web.send(request)
        let answer = try? JSONDecoder().decode(Answer.self, from: data)
        guard response.statusCode == 200, let token = answer?.access_token else {
            // Taken back in the person's Google account, or too old.
            if answer?.error == "invalid_grant" { throw SyncProblem.signedOut }
            throw response.statusCode >= 500 ? SyncProblem.offline : SyncProblem.unexpected(response.statusCode, answer?.error ?? "")
        }
        if let refresh = answer?.refresh_token { try keychain.set(refresh, for: Self.account) }
        lock.withLock { access = (token, Date.now.addingTimeInterval((answer?.expires_in ?? 3600) - 60)) }
        return token
    }

    @MainActor
    private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        let window: ASPresentationAnchor?
        var session: ASWebAuthenticationSession?
        init(_ window: ASPresentationAnchor?) { self.window = window }
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window ?? ASPresentationAnchor() }
    }
}
