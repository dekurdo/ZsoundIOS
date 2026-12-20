// Zsound iOS: optional account (Apple / Google through Supabase OAuth + PKCE) and silent library sync.
// Guest mode stays the default. Only lightweight JSON goes to the cloud: no audio files, disk cache or artwork.
import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

struct ZSAccountSession: Codable, Equatable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var userId: String
    var email: String?
    var displayName: String?
    var avatarURL: String?

    var label: String { displayName ?? email ?? "Compte Zsound" }

    var initials: String {
        let parts = label.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "@" }).prefix(2)
        let s = parts.compactMap(\.first).map { String($0) }.joined().uppercased()
        return s.isEmpty ? "Z" : s
    }
}

enum ZSAuthProvider: String {
    case apple
    case google
}

@MainActor
final class AccountStore: NSObject, ObservableObject {
    @Published private(set) var session: ZSAccountSession?
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var isSyncing = false
    @Published var lastError: String?

    static let redirect = "zsound://auth-callback"

    /// Supabase project URL and anon key, read from the uncommitted SupabaseConfig.plist.
    private let baseURL: URL?
    private let anonKey: String
    private let library: LibraryStore
    private let onMerged: @MainActor () -> Void
    private var webSession: ASWebAuthenticationSession?
    private var debounceTask: Task<Void, Never>?
    private var resyncPending = false
    /// updated_at of the cloud row after our last sync: a different value means another device wrote it.
    private var lastRemoteSeen: String?

    var isConfigured: Bool { baseURL != nil && !anonKey.isEmpty }

    init(library: LibraryStore, onMerged: @escaping @MainActor () -> Void) {
        self.library = library
        self.onMerged = onMerged
        let cfg = Bundle.main.url(forResource: "SupabaseConfig", withExtension: "plist")
            .flatMap { NSDictionary(contentsOf: $0) as? [String: Any] } ?? [:]
        baseURL = (cfg["SUPABASE_URL"] as? String).flatMap { URL(string: $0) }
        anonKey = cfg["SUPABASE_ANON_KEY"] as? String ?? ""
        super.init()
        session = AccountKeychain.load()
        lastSyncAt = UserDefaults.standard.object(forKey: "zs.account.lastSync") as? Date
        lastRemoteSeen = UserDefaults.standard.string(forKey: "zs.account.remoteSeen")
        library.onLocalChange = { [weak self] in
            Task { @MainActor in self?.scheduleSync() }
        }
    }

    // MARK: - Sign in / out

    func signIn(with provider: ZSAuthProvider) {
        guard let base = baseURL, isConfigured else {
            lastError = "La connexion n'est pas encore configurée dans cette version."
            return
        }
        let verifier = Self.randomVerifier()
        var comps = URLComponents(url: base.appendingPathComponent("auth/v1/authorize"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "provider", value: provider.rawValue),
            URLQueryItem(name: "redirect_to", value: Self.redirect),
            URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "s256"),
        ]
        guard let url = comps?.url else { return }
        lastError = nil
        let auth = ASWebAuthenticationSession(url: url, callback: .customScheme("zsound")) { [weak self] callbackURL, error in
            Task { @MainActor in
                guard let self else { return }
                self.webSession = nil
                if let error {
                    if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                        self.lastError = "Connexion impossible. Réessaie."
                    }
                    return
                }
                let items = callbackURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
                guard let code = items.first(where: { $0.name == "code" })?.value else {
                    self.lastError = items.first(where: { $0.name == "error_description" })?.value ?? "Connexion refusée."
                    return
                }
                await self.exchange(code: code, verifier: verifier)
            }
        }
        auth.presentationContextProvider = self
        webSession = auth
        auth.start()
    }

    /// Signs out without touching the local library.
    func signOut() {
        if let base = baseURL, let token = session?.accessToken {
            var req = URLRequest(url: base.appendingPathComponent("auth/v1/logout"))
            req.httpMethod = "POST"
            authorize(&req, token: token)
            let request = req
            Task { _ = try? await URLSession.shared.data(for: request) }
        }
        debounceTask?.cancel()
        setSession(nil)
        lastSyncAt = nil
        lastRemoteSeen = nil
        UserDefaults.standard.removeObject(forKey: "zs.account.lastSync")
        UserDefaults.standard.removeObject(forKey: "zs.account.remoteSeen")
    }

    private func exchange(code: String, verifier: String) async {
        do {
            let s = try await tokenRequest(grant: "pkce", body: ["auth_code": code, "code_verifier": verifier])
            setSession(s)
            lastRemoteSeen = nil // first sync merges the cloud library with this one
            await syncNow()
        } catch {
            lastError = "Connexion impossible. Réessaie."
        }
    }

    private func setSession(_ s: ZSAccountSession?) {
        session = s
        AccountKeychain.save(s)
    }

    // MARK: - Sync

    /// Debounced sync after a local change or when the app comes back to the foreground.
    func scheduleSync(delay: Duration = .seconds(5)) {
        guard session != nil, isConfigured else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    /// Pull (merge only what another device changed), then push this library.
    func syncNow() async {
        guard session != nil, let base = baseURL else { return }
        if isSyncing {
            resyncPending = true
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            if resyncPending {
                resyncPending = false
                scheduleSync()
            }
        }
        do {
            let token = try await validAccessToken()
            guard let uid = session?.userId else { return }
            let table = base.appendingPathComponent("rest/v1/zsound_library")

            var pullComps = URLComponents(url: table, resolvingAgainstBaseURL: false)
            pullComps?.queryItems = [
                URLQueryItem(name: "select", value: "payload,updated_at"),
                URLQueryItem(name: "user_id", value: "eq.\(uid)"),
            ]
            guard let pullURL = pullComps?.url else { return }
            var pull = URLRequest(url: pullURL)
            authorize(&pull, token: token)
            let (data, resp) = try await URLSession.shared.data(for: pull)
            try Self.check(resp)
            let rows = try Self.decoder.decode([CloudRow].self, from: data)
            if let row = rows.first, row.updatedAt != lastRemoteSeen, let remote = row.payload {
                let remoteDate = Self.parseTimestamp(row.updatedAt) ?? .distantPast
                library.mergeCloudBackup(remote, applyPreferences: remoteDate > library.lastPrefsChangeAt)
                onMerged()
            }

            var b = library.buildPortableBackup(manifestOverride: [])
            b.playLog = Array(b.playLog.suffix(500))
            var pushComps = URLComponents(url: table, resolvingAgainstBaseURL: false)
            pushComps?.queryItems = [URLQueryItem(name: "on_conflict", value: "user_id")]
            guard let pushURL = pushComps?.url else { return }
            var push = URLRequest(url: pushURL)
            push.httpMethod = "POST"
            authorize(&push, token: token)
            push.setValue("resolution=merge-duplicates,return=representation", forHTTPHeaderField: "Prefer")
            push.httpBody = try Self.encoder.encode(CloudUpsert(userId: uid, payload: b))
            let (saved, pushResp) = try await URLSession.shared.data(for: push)
            try Self.check(pushResp)
            lastRemoteSeen = (try? Self.decoder.decode([CloudStamp].self, from: saved))?.first?.updatedAt
            lastSyncAt = Date()
            UserDefaults.standard.set(lastRemoteSeen, forKey: "zs.account.remoteSeen")
            UserDefaults.standard.set(lastSyncAt, forKey: "zs.account.lastSync")
        } catch {
            // Offline or server hiccup: retry quietly later.
            scheduleSync(delay: .seconds(60))
        }
    }

    // MARK: - Supabase REST

    private struct CloudRow: Decodable {
        let payload: ZsoundPortableBackup?
        let updatedAt: String
        enum CodingKeys: String, CodingKey {
            case payload
            case updatedAt = "updated_at"
        }
    }

    private struct CloudStamp: Decodable {
        let updatedAt: String
        enum CodingKeys: String, CodingKey { case updatedAt = "updated_at" }
    }

    private struct CloudUpsert: Encodable {
        let userId: String
        let payload: ZsoundPortableBackup
        enum CodingKeys: String, CodingKey {
            case userId = "user_id"
            case payload
        }
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String
        let expiresIn: Double?
        let user: User

        struct User: Decodable {
            let id: String
            let email: String?
            let userMetadata: Meta?
        }

        struct Meta: Decodable {
            let fullName: String?
            let name: String?
            let avatarUrl: String?
            let picture: String?
        }
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private func authorize(_ req: inout URLRequest, token: String) {
        req.setValue(anonKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }

    private static func check(_ resp: URLResponse) throws {
        guard let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
            throw URLError(.badServerResponse)
        }
    }

    private func tokenRequest(grant: String, body: [String: String]) async throws -> ZSAccountSession {
        guard let base = baseURL else { throw URLError(.badURL) }
        var comps = URLComponents(url: base.appendingPathComponent("auth/v1/token"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "grant_type", value: grant)]
        guard let url = comps?.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(anonKey, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.check(resp)
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        let t = try d.decode(TokenResponse.self, from: data)
        let meta = t.user.userMetadata
        return ZSAccountSession(
            accessToken: t.accessToken,
            refreshToken: t.refreshToken,
            expiresAt: Date().addingTimeInterval(t.expiresIn ?? 3600),
            userId: t.user.id,
            email: t.user.email,
            displayName: meta?.fullName ?? meta?.name,
            avatarURL: meta?.avatarUrl ?? meta?.picture
        )
    }

    private func validAccessToken() async throws -> String {
        guard let s = session else { throw URLError(.userAuthenticationRequired) }
        if s.expiresAt.timeIntervalSinceNow > 60 { return s.accessToken }
        do {
            let fresh = try await tokenRequest(grant: "refresh_token", body: ["refresh_token": s.refreshToken])
            setSession(fresh)
            return fresh.accessToken
        } catch let error as URLError where error.code == .badServerResponse {
            // Refresh token revoked: back to guest mode, local data untouched.
            setSession(nil)
            lastError = "Session expirée : reconnecte-toi pour synchroniser."
            throw error
        }
    }

    // MARK: - PKCE

    private static func randomVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    private static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Supabase returns timestamptz in UTC ("2026-12-20T21:14:03.123456+00:00"); seconds are enough here.
    static func parseTimestamp(_ raw: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: String(raw.prefix(19)))
    }
}

extension AccountStore: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let key = scenes.flatMap(\.windows).first(where: \.isKeyWindow) { return key }
            return scenes.first.flatMap(\.windows.first) ?? UIWindow(windowScene: scenes[0])
        }
    }
}

/// Session tokens live in the Keychain, on this device only (never in iCloud Keychain).
enum AccountKeychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.zsound.account",
            kSecAttrAccount as String: "session",
        ]
    }

    static func load() -> ZSAccountSession? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(ZSAccountSession.self, from: data)
    }

    static func save(_ session: ZSAccountSession?) {
        SecItemDelete(query as CFDictionary)
        guard let session, let data = try? JSONEncoder().encode(session) else { return }
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
