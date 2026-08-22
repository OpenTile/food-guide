import AuthenticationServices
import Foundation
import Observation
import Security
import SwiftUI
import WorkOS

private let prototypeClientID = "client_01M0NNSG9GZFVT4GVPR03GS6BS"
private let prototypeCallbackURL = URL(
    string: "https://food-guide-staging.up.railway.app/auth/callback"
)!

/// A throwaway harness for comparing direct native tokens with a Bun-managed session.
struct AuthBoundaryPrototypeView: View {
    @State private var model = AuthBoundaryPrototypeModel()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    intro
                    boundaryPicker
                    statePanel
                    actions
                    evidencePanel
                    walkthrough
                }
                .padding()
            }
            .navigationTitle("Auth boundary prototype")
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PROTOTYPE — discard after issue 29")
                .font(.caption.bold())
                .foregroundStyle(.orange)
            Text(
                "Question: should Food Guide own WorkOS access and refresh tokens on iOS, "
                    + "or should Bun own them behind an application session?"
            )
            .font(.headline)
            Text("No token, authorization code, verifier, or User identifier is rendered or logged.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var boundaryPicker: some View {
        Picker("Session boundary", selection: $model.boundary) {
            ForEach(AuthBoundary.allCases) { boundary in
                Text(boundary.rawValue).tag(boundary)
            }
        }
        .pickerStyle(.segmented)
        .disabled(model.isBusy)
    }

    private var statePanel: some View {
        GroupBox("Current state") {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.status)
                if let errorMessage = model.errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actions: some View {
        HStack {
            Button("Sign in") { Task { await model.signIn() } }
                .buttonStyle(.borderedProminent)
            Button("Refresh now") { Task { await model.refresh() } }
                .buttonStyle(.bordered)
            Button("Log out") { Task { await model.logOut() } }
                .buttonStyle(.bordered)
        }
        .disabled(model.isBusy)
    }

    @ViewBuilder
    private var evidencePanel: some View {
        if let evidence = model.evidence {
            GroupBox("Observed evidence") {
                VStack(alignment: .leading, spacing: 10) {
                    evidenceRow("HTTPS callback", evidence.httpsCallback)
                    evidenceRow("Code + PKCE", evidence.pkceExchange)
                    evidenceRow("JWT alg", evidence.alg ?? "Missing")
                    evidenceRow("JWT client_id", evidence.clientId ?? "Missing")
                    evidenceRow(
                        "JWT aud",
                        evidence.aud.isEmpty ? "Absent" : evidence.aud.joined(separator: ", ")
                    )
                    evidenceRow("Session location", evidence.sessionLocation)
                    evidenceRow("Access token changed", evidence.accessTokenChanged.answer)
                    evidenceRow("Refresh token rotated", evidence.refreshTokenRotated.answer)
                    evidenceRow(
                        "Bun received iOS bearer header",
                        evidence.authorizationHeaderReceived.answer
                    )
                    evidenceRow("Local session cleared", evidence.localSessionCleared.answer)
                    evidenceRow("WorkOS logout callback", evidence.workOSLogoutCallback.answer)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var walkthrough: some View {
        GroupBox("Guided walkthrough") {
            VStack(alignment: .leading, spacing: 8) {
                Text("1. Sign in and inspect the callback, PKCE, JWT, and storage rows.")
                Text("2. Refresh now and check whether both tokens changed.")
                Text("3. Log out and check local clearing plus the WorkOS callback.")
                Text("4. Sign in again and note whether Hosted UI reuses the previous session.")
                Text("Repeat all four steps for the other boundary, then compare ownership burden.")
                    .fontWeight(.semibold)
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func evidenceRow(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.monospaced())
        }
    }
}

private enum AuthBoundary: String, CaseIterable, Identifiable {
    case native = "Direct native"
    case bun = "Bun-managed"

    var id: Self { self }
}

@MainActor
@Observable
private final class AuthBoundaryPrototypeModel {
    var boundary = AuthBoundary.native
    var evidence: PrototypeEvidence?
    var errorMessage: String?
    var isBusy = false
    var status = "Ready. Select a boundary and sign in."

    private let browser = AuthenticationBrowser()
    private let publicClient = PublicClient(clientID: prototypeClientID)

    func signIn() async {
        await perform("Opening AuthKit Hosted UI…") {
            switch boundary {
            case .native: try await signInNatively()
            case .bun: try await signInThroughBun()
            }
        }
    }

    func refresh() async {
        await perform("Refreshing the session…") {
            switch boundary {
            case .native: try await refreshNatively()
            case .bun: try await refreshThroughBun()
            }
        }
    }

    func logOut() async {
        await perform("Clearing the application session and opening WorkOS logout…") {
            switch boundary {
            case .native: try await logOutNatively()
            case .bun: try await logOutThroughBun()
            }
        }
    }

    private func perform(
        _ pendingStatus: String,
        operation: () async throws -> PrototypeEvidence
    ) async {
        isBusy = true
        errorMessage = nil
        status = pendingStatus
        do {
            evidence = try await operation()
            status = "Complete. Review the observed evidence below."
        } catch {
            status = "The prototype action did not complete."
            errorMessage = safeErrorMessage(for: error)
        }
        isBusy = false
    }

    private func signInNatively() async throws -> PrototypeEvidence {
        let authorization = try publicClient.getAuthorizationUrlWithPKCE(
            redirectUri: prototypeCallbackURL.absoluteString,
            provider: "authkit"
        )
        let callback = try await browser.open(authorization.url)
        let result = try callbackResult(callback)
        guard result.state == authorization.state else { throw PrototypeError.stateMismatch }

        let authentication = try await publicClient.authenticateWithCode(
            code: result.code,
            codeVerifier: authorization.codeVerifier
        )
        let remoteEvidence = try await nativeBearerEvidence(authentication.accessToken)
        try PrototypeTokenStore.save(
            accessToken: authentication.accessToken,
            refreshToken: authentication.refreshToken
        )

        return PrototypeEvidence(
            jwt: remoteEvidence.jwt,
            httpsCallback: "Captured by ASWebAuthenticationSession at the associated HTTPS URL",
            pkceExchange: "Exchanged on iOS with WorkOS PublicClient",
            sessionLocation: "Access and refresh tokens in the iOS Keychain",
            authorizationHeaderReceived: remoteEvidence.authorizationHeaderReceived
        )
    }

    private func signInThroughBun() async throws -> PrototypeEvidence {
        let start: BunStartResponse = try await bunRequest(path: "bun/start", body: EmptyBody())
        let callback = try await browser.open(start.authorizationUrl)
        let result = try callbackResult(callback)
        let response: BunEvidenceResponse = try await bunRequest(
            path: "bun/exchange",
            body: BunExchangeRequest(
                attemptId: start.attemptId,
                code: result.code,
                state: result.state
            )
        )
        return response.prototypeEvidence(
            httpsCallback: "Captured by ASWebAuthenticationSession at the associated HTTPS URL",
            pkceExchange: "Exchanged by Bun; iOS relayed the one-use callback values"
        )
    }

    private func refreshNatively() async throws -> PrototypeEvidence {
        let old = try PrototypeTokenStore.load()
        let authentication = try await refreshPublicClient(refreshToken: old.refreshToken)
        let remoteEvidence = try await nativeBearerEvidence(authentication.accessToken)
        try PrototypeTokenStore.save(
            accessToken: authentication.accessToken,
            refreshToken: authentication.refreshToken
        )
        return PrototypeEvidence(
            jwt: remoteEvidence.jwt,
            httpsCallback: evidence?.httpsCallback ?? "Already completed",
            pkceExchange: evidence?.pkceExchange ?? "Already completed",
            sessionLocation: "Access and refresh tokens in the iOS Keychain",
            accessTokenChanged: authentication.accessToken != old.accessToken,
            refreshTokenRotated: authentication.refreshToken != old.refreshToken,
            authorizationHeaderReceived: remoteEvidence.authorizationHeaderReceived
        )
    }

    private func refreshPublicClient(refreshToken: String) async throws -> NativeRefreshResponse {
        let endpoint = URL(string: "https://api.workos.com/user_management/authenticate")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "Idempotency-Key")
        request.httpBody = try JSONEncoder().encode(
            NativeRefreshRequest(
                clientId: prototypeClientID,
                refreshToken: refreshToken
            )
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
            (200..<300).contains(http.statusCode)
        else {
            throw PrototypeError.serverRejectedRequest
        }
        return try JSONDecoder().decode(NativeRefreshResponse.self, from: data)
    }

    private func refreshThroughBun() async throws -> PrototypeEvidence {
        let response: BunEvidenceResponse = try await bunRequest(
            path: "bun/refresh",
            body: EmptyBody()
        )
        return response.prototypeEvidence(
            httpsCallback: evidence?.httpsCallback ?? "Already completed",
            pkceExchange: evidence?.pkceExchange ?? "Already completed"
        )
    }

    private func logOutNatively() async throws -> PrototypeEvidence {
        let tokens = try PrototypeTokenStore.load()
        let sessionId = try JWTMetadata.sessionId(tokens.accessToken)
        try PrototypeTokenStore.clear()
        let callback = try await browser.open(logoutURL(sessionId: sessionId))
        guard callback.matchesPrototypeCallback else { throw PrototypeError.invalidCallback }
        var result = evidence ?? PrototypeEvidence.empty(
            sessionLocation: "Access and refresh tokens in the iOS Keychain"
        )
        result.localSessionCleared = true
        result.workOSLogoutCallback = true
        return result
    }

    private func logOutThroughBun() async throws -> PrototypeEvidence {
        let response: BunLogoutResponse = try await bunRequest(
            path: "bun/logout",
            body: EmptyBody()
        )
        let callback = try await browser.open(response.logoutUrl)
        guard callback.matchesPrototypeCallback else { throw PrototypeError.invalidCallback }
        var result = evidence ?? PrototypeEvidence.empty(
            sessionLocation: "Bun memory; iOS receives only an HTTP-only session cookie"
        )
        result.localSessionCleared = response.localSessionCleared
        result.workOSLogoutCallback = true
        return result
    }

    private func nativeBearerEvidence(_ accessToken: String) async throws
        -> NativeEvidenceResponse
    {
        var request = URLRequest(url: prototypeAPIURL(path: "native/evidence"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw PrototypeError.serverRejectedRequest
        }
        return try JSONDecoder().decode(NativeEvidenceResponse.self, from: data)
    }

    private func bunRequest<Response: Decodable, Body: Encodable>(
        path: String,
        body: Body
    ) async throws -> Response {
        var request = URLRequest(url: prototypeAPIURL(path: path))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw PrototypeError.serverRejectedRequest
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private func prototypeAPIURL(path: String) -> URL {
        path.split(separator: "/").reduce(
            AppConfiguration.backendBaseURL
                .appendingPathComponent("prototype")
                .appendingPathComponent("auth")
        ) { url, component in
            url.appendingPathComponent(String(component))
        }
    }

    private func callbackResult(_ url: URL) throws -> (code: String, state: String) {
        guard url.matchesPrototypeCallback,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let code = components.queryItems?.first(where: { $0.name == "code" })?.value,
              let state = components.queryItems?.first(where: { $0.name == "state" })?.value
        else {
            throw PrototypeError.invalidCallback
        }
        return (code, state)
    }

    private func logoutURL(sessionId: String) throws -> URL {
        var components = URLComponents(
            string: "https://api.workos.com/user_management/sessions/logout"
        )!
        components.queryItems = [
            URLQueryItem(name: "session_id", value: sessionId),
            URLQueryItem(name: "return_to", value: prototypeCallbackURL.absoluteString),
        ]
        guard let url = components.url else { throw PrototypeError.invalidCallback }
        return url
    }

    private func safeErrorMessage(for error: Error) -> String {
        switch error {
        case PrototypeError.noNativeSession:
            "Sign in with the direct native boundary first."
        case PrototypeError.stateMismatch:
            "The OAuth state did not match; the exchange was stopped."
        case PrototypeError.invalidCallback:
            "The HTTPS callback did not contain the expected safe shape."
        case PrototypeError.serverRejectedRequest:
            "The staging companion rejected the request. No response body was displayed."
        default:
            "The operation failed. Sensitive error details are intentionally suppressed."
        }
    }
}

private struct PrototypeEvidence {
    var alg: String?
    var aud: [String]
    var clientId: String?
    var httpsCallback: String
    var pkceExchange: String
    var sessionLocation: String
    var accessTokenChanged: Bool?
    var refreshTokenRotated: Bool?
    var authorizationHeaderReceived: Bool?
    var localSessionCleared: Bool?
    var workOSLogoutCallback: Bool?

    init(
        jwt: JwtEvidence,
        httpsCallback: String,
        pkceExchange: String,
        sessionLocation: String,
        accessTokenChanged: Bool? = nil,
        refreshTokenRotated: Bool? = nil,
        authorizationHeaderReceived: Bool? = nil,
        localSessionCleared: Bool? = nil,
        workOSLogoutCallback: Bool? = nil
    ) {
        alg = jwt.alg
        aud = jwt.aud
        clientId = jwt.clientId
        self.httpsCallback = httpsCallback
        self.pkceExchange = pkceExchange
        self.sessionLocation = sessionLocation
        self.accessTokenChanged = accessTokenChanged
        self.refreshTokenRotated = refreshTokenRotated
        self.authorizationHeaderReceived = authorizationHeaderReceived
        self.localSessionCleared = localSessionCleared
        self.workOSLogoutCallback = workOSLogoutCallback
    }

    static func empty(sessionLocation: String) -> Self {
        Self(
            jwt: JwtEvidence(alg: nil, aud: [], clientId: nil),
            httpsCallback: "Not observed",
            pkceExchange: "Not observed",
            sessionLocation: sessionLocation
        )
    }
}

private struct JwtEvidence: Codable {
    let alg: String?
    let aud: [String]
    let clientId: String?
}

private struct NativeEvidenceResponse: Decodable {
    let alg: String?
    let aud: [String]
    let clientId: String?
    let authorizationHeaderReceived: Bool

    var jwt: JwtEvidence { JwtEvidence(alg: alg, aud: aud, clientId: clientId) }
}

private struct NativeRefreshRequest: Encodable {
    let grantType = "refresh_token"
    let clientId: String
    let refreshToken: String

    private enum CodingKeys: String, CodingKey {
        case grantType = "grant_type"
        case clientId = "client_id"
        case refreshToken = "refresh_token"
    }
}

private struct NativeRefreshResponse: Decodable {
    let accessToken: String
    let refreshToken: String

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
    }
}

private struct BunEvidenceResponse: Decodable {
    let alg: String?
    let aud: [String]
    let clientId: String?
    let accessTokenChanged: Bool
    let refreshTokenRotated: Bool
    let sessionLocation: String

    func prototypeEvidence(httpsCallback: String, pkceExchange: String) -> PrototypeEvidence {
        PrototypeEvidence(
            jwt: JwtEvidence(alg: alg, aud: aud, clientId: clientId),
            httpsCallback: httpsCallback,
            pkceExchange: pkceExchange,
            sessionLocation: sessionLocation,
            accessTokenChanged: accessTokenChanged,
            refreshTokenRotated: refreshTokenRotated
        )
    }
}

private struct BunStartResponse: Decodable {
    let authorizationUrl: URL
    let attemptId: String
}

private struct BunExchangeRequest: Encodable {
    let attemptId: String
    let code: String
    let state: String
}

private struct BunLogoutResponse: Decodable {
    let logoutUrl: URL
    let localSessionCleared: Bool
}

private struct EmptyBody: Encodable {}

private enum PrototypeError: Error {
    case invalidCallback
    case noNativeSession
    case serverRejectedRequest
    case stateMismatch
}

private final class AuthenticationBrowser: NSObject,
    ASWebAuthenticationPresentationContextProviding
{
    private var session: ASWebAuthenticationSession?

    @MainActor
    func open(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callback: .https(
                    host: prototypeCallbackURL.host!,
                    path: prototypeCallbackURL.path
                )
            ) { [weak self] callback, error in
                self?.session = nil
                if let callback {
                    continuation.resume(returning: callback)
                } else {
                    continuation.resume(throwing: error ?? PrototypeError.invalidCallback)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            guard session.start() else {
                self.session = nil
                continuation.resume(throwing: PrototypeError.invalidCallback)
                return
            }
        }
    }

    @MainActor
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first!
        if let keyWindow = windowScene.windows.first(where: \.isKeyWindow) {
            return keyWindow
        }
        if #available(iOS 26.0, *) {
            return ASPresentationAnchor(windowScene: windowScene)
        }
        return ASPresentationAnchor()
    }
}

private struct StoredPrototypeTokens: Codable {
    let accessToken: String
    let refreshToken: String
}

private enum PrototypeTokenStore {
    private static let account = "auth-boundary-prototype"
    private static let service = "com.opentile.FoodGuide.AuthBoundaryPrototype"

    static func save(accessToken: String, refreshToken: String) throws {
        let data = try JSONEncoder().encode(
            StoredPrototypeTokens(accessToken: accessToken, refreshToken: refreshToken)
        )
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data,
        ]
        let update = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if update == errSecItemNotFound {
            var item = baseQuery
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw PrototypeError.noNativeSession
            }
        } else if update != errSecSuccess {
            throw PrototypeError.noNativeSession
        }
    }

    static func load() throws -> StoredPrototypeTokens {
        var query = baseQuery
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else {
            throw PrototypeError.noNativeSession
        }
        return try JSONDecoder().decode(StoredPrototypeTokens.self, from: data)
    }

    static func clear() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PrototypeError.noNativeSession
        }
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
    }
}

private enum JWTMetadata {
    static func sessionId(_ token: String) throws -> String {
        let payload = try part(token, index: 1)
        guard let value = payload["sid"] as? String else {
            throw PrototypeError.invalidCallback
        }
        return value
    }

    private static func part(_ token: String, index: Int) throws -> [String: Any] {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.indices.contains(index),
              let data = Data(base64URLEncoded: String(parts[index])),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw PrototypeError.invalidCallback
        }
        return json
    }
}

private extension Data {
    init?(base64URLEncoded value: String) {
        var value = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        self.init(base64Encoded: value)
    }
}

private extension URL {
    var matchesPrototypeCallback: Bool {
        scheme == prototypeCallbackURL.scheme
            && host == prototypeCallbackURL.host
            && path == prototypeCallbackURL.path
    }
}

private extension Optional where Wrapped == Bool {
    var answer: String {
        switch self {
        case true: "Yes"
        case false: "No"
        case nil: "Not observed"
        }
    }
}
