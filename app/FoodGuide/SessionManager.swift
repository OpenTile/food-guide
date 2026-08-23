import ComposableArchitecture
import Foundation

nonisolated struct SessionCredentialRecord:
    Codable,
    CustomDebugStringConvertible,
    CustomReflectable,
    Equatable,
    Sendable
{
    static let currentVersion = 1

    let version: Int
    let accessToken: String
    let refreshToken: String

    init?(accessToken: String, refreshToken: String) {
        guard !accessToken.isEmpty, !refreshToken.isEmpty else { return nil }
        self.version = Self.currentVersion
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        let accessToken = try container.decode(String.self, forKey: .accessToken)
        let refreshToken = try container.decode(String.self, forKey: .refreshToken)
        guard
            version == Self.currentVersion,
            !accessToken.isEmpty,
            !refreshToken.isEmpty
        else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid session record")
            )
        }
        self.version = version
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }

    var customMirror: Mirror {
        Mirror(self, children: ["version": version], displayStyle: .struct)
    }

    var debugDescription: String {
        "SessionCredentialRecord(version: \(version), credentials: <redacted>)"
    }

    private enum CodingKeys: String, CodingKey {
        case accessToken
        case refreshToken
        case version
    }
}

nonisolated struct PendingLogout:
    Codable,
    CustomDebugStringConvertible,
    CustomReflectable,
    Equatable,
    Sendable
{
    let sessionID: String

    init(sessionID: String) {
        self.sessionID = sessionID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sessionID = try container.decode(String.self, forKey: .sessionID)
        guard !sessionID.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid pending logout")
            )
        }
        self.sessionID = sessionID
    }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }

    var debugDescription: String {
        "PendingLogout(sessionID: <redacted>)"
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID
    }
}

nonisolated struct AccessTokenMetadata: Equatable, Sendable {
    let expiration: Date
    let sessionID: String
}

@DependencyClient
nonisolated struct SessionStoreClient {
    var deleteCredentials: @Sendable () throws -> Void
    var deletePendingLogout: @Sendable () throws -> Void
    var loadCredentials: @Sendable () throws -> SessionCredentialRecord?
    var loadPendingLogout: @Sendable () throws -> PendingLogout?
    var replaceCredentials: @Sendable (_ credentials: SessionCredentialRecord) throws -> Void
    var replacePendingLogout: @Sendable (_ pendingLogout: PendingLogout) throws -> Void
}

@DependencyClient
nonisolated struct InstallationClient {
    var prepare: @Sendable () throws -> Void
}

actor SessionManager {
    typealias AccessTokenDecoder = @Sendable (String) throws -> AccessTokenMetadata

    private enum LifecycleState {
        case unrestored
        case restoring
        case signingIn
        case signedOut
        case credentials(SessionCredentialRecord)
        case pendingPersistence(SessionCredentialRecord)
        case pendingLogoutNeedsCredentialDeletion
        case pendingLogoutReady
        case terminalCleanup
        case secureStorageFailure
    }

    private struct InFlightRefresh {
        let generation: Int
        let id: Int
        let task: Task<SessionCredentialRecord, Error>
    }

    private struct InFlightRestoration {
        let id: Int
        let task: Task<AuthenticationStatus, Never>
    }

    private let installation: InstallationClient
    private let store: SessionStoreClient
    private let browser: AuthenticationBrowserClient
    private let workOS: WorkOSSessionClient
    private let now: @Sendable () -> Date
    private let uuid: @Sendable () -> UUID
    private let decodeAccessToken: AccessTokenDecoder
    private var credentialGeneration = 0
    private var inFlightRefresh: InFlightRefresh?
    private var inFlightRestoration: InFlightRestoration?
    private var nextRefreshID = 0
    private var nextRestorationID = 0
    private var state = LifecycleState.unrestored
    private var unpersistedPendingLogout: PendingLogout?

    init(
        installation: InstallationClient,
        store: SessionStoreClient,
        browser: AuthenticationBrowserClient = .unavailable,
        workOS: WorkOSSessionClient = .unavailable,
        now: @escaping @Sendable () -> Date = Date.init,
        uuid: @escaping @Sendable () -> UUID = UUID.init,
        decodeAccessToken: @escaping AccessTokenDecoder = AccessTokenMetadata.decode
    ) {
        self.installation = installation
        self.store = store
        self.browser = browser
        self.workOS = workOS
        self.now = now
        self.uuid = uuid
        self.decodeAccessToken = decodeAccessToken
    }

    func restore() async -> AuthenticationStatus {
        if let inFlightRestoration {
            return await inFlightRestoration.task.value
        }

        nextRestorationID += 1
        let id = nextRestorationID
        let task = Task { @concurrent in
            await self.performRestoration()
        }
        inFlightRestoration = InFlightRestoration(id: id, task: task)

        let status = await task.value
        if inFlightRestoration?.id == id {
            inFlightRestoration = nil
        }
        return status
    }

    private func performRestoration() async -> AuthenticationStatus {
        if unpersistedPendingLogout != nil {
            return await finishUnpersistedPendingLogout()
        }

        switch state {
        case .terminalCleanup:
            return finishTerminalCleanup()
        case .pendingPersistence:
            return await refresh()
        case .pendingLogoutNeedsCredentialDeletion:
            return finishPendingLogoutCredentialDeletion()
        case .pendingLogoutReady:
            return .pendingLogout
        case .credentials, .restoring, .secureStorageFailure, .signedOut, .signingIn,
             .unrestored:
            break
        }

        credentialGeneration += 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        state = .restoring

        let storedCredentials: SessionCredentialRecord?
        do {
            try installation.prepare()
            if try store.loadPendingLogout() != nil {
                state = .pendingLogoutNeedsCredentialDeletion
                return finishPendingLogoutCredentialDeletion()
            }
            storedCredentials = try store.loadCredentials()
        } catch {
            state = .secureStorageFailure
            return .secureStorageFailure
        }

        guard let storedCredentials else {
            state = .signedOut
            return .signedOut
        }
        state = .credentials(storedCredentials)
        if
            let metadata = try? decodeAccessToken(storedCredentials.accessToken),
            metadata.expiration.timeIntervalSince(now()) > 60
        {
            return .authenticated
        }
        return await refresh()
    }

    func establish(_ credentials: SessionCredentialRecord) -> AuthenticationStatus {
        guard
            let metadata = try? decodeAccessToken(credentials.accessToken),
            metadata.expiration.timeIntervalSince(now()) > 60
        else {
            return .configurationFailure
        }
        switch state {
        case .pendingLogoutReady:
            return .pendingLogout
        case .pendingLogoutNeedsCredentialDeletion, .terminalCleanup:
            return .secureStorageFailure
        case .credentials, .pendingPersistence, .restoring, .secureStorageFailure, .signedOut,
             .signingIn, .unrestored:
            break
        }

        credentialGeneration += 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil

        do {
            try store.replaceCredentials(credentials)
            state = .credentials(credentials)
            return .authenticated
        } catch {
            let pendingLogout = PendingLogout(sessionID: metadata.sessionID)
            do {
                try store.replacePendingLogout(pendingLogout)
                state = .pendingLogoutNeedsCredentialDeletion
                _ = finishPendingLogoutCredentialDeletion()
            } catch {
                unpersistedPendingLogout = pendingLogout
                state = .secureStorageFailure
            }
            return .secureStorageFailure
        }
    }

    func signIn() async -> AuthenticationSignInResult {
        guard case .signedOut = state else { return .failed }
        state = .signingIn

        do {
            let request = try workOS.createAuthorizationRequest()
            let callbackURL = try await browser.authenticate(
                request.authorizationURL,
                request.callbackMatcher
            )
            guard case .signingIn = state else { return .failed }
            let code = try Self.authorizationCode(
                from: callbackURL,
                request: request
            )
            let credentials = try await workOS.exchangeAuthorizationCode(
                code,
                request.codeVerifier
            )
            guard case .signingIn = state else { return .failed }
            let status = establish(credentials)
            if status == .authenticated {
                return .authenticated
            }
            if status == .secureStorageFailure {
                switch state {
                case .pendingLogoutNeedsCredentialDeletion, .pendingLogoutReady:
                    let cleanupStatus = await finishPendingLogout()
                    return cleanupStatus == .signedOut ? .failed : .unavailable
                case .credentials, .pendingPersistence, .restoring, .secureStorageFailure,
                     .signedOut, .signingIn, .terminalCleanup, .unrestored:
                    if unpersistedPendingLogout != nil {
                        let cleanupStatus = await finishUnpersistedPendingLogout()
                        return cleanupStatus == .signedOut ? .failed : .unavailable
                    }
                    return .unavailable
                }
            }
            if status == .pendingLogout {
                return .unavailable
            }
            resetSignInIfNeeded()
            return .failed
        } catch is CancellationError {
            resetSignInIfNeeded()
            return .cancelled
        } catch {
            resetSignInIfNeeded()
            return .failed
        }
    }

    func refresh() async -> AuthenticationStatus {
        let credentials: SessionCredentialRecord
        switch state {
        case .pendingLogoutReady:
            return .pendingLogout
        case .pendingLogoutNeedsCredentialDeletion:
            return finishPendingLogoutCredentialDeletion()
        case .terminalCleanup:
            return finishTerminalCleanup()
        case let .pendingPersistence(pendingPersistence):
            do {
                try store.replaceCredentials(pendingPersistence)
                state = .credentials(pendingPersistence)
                guard
                    let metadata = try? decodeAccessToken(pendingPersistence.accessToken)
                else {
                    return .configurationFailure
                }
                guard metadata.expiration.timeIntervalSince(now()) > 60 else {
                    return await refresh()
                }
                return .authenticated
            } catch {
                return .secureStorageFailure
            }
        case let .credentials(storedCredentials):
            credentials = storedCredentials
        case .restoring, .signingIn, .unrestored:
            return .restoring
        case .secureStorageFailure:
            return .secureStorageFailure
        case .signedOut:
            return .signedOut
        }

        let refresh: InFlightRefresh
        if let inFlightRefresh {
            refresh = inFlightRefresh
        } else {
            nextRefreshID += 1
            let generation = credentialGeneration
            let id = nextRefreshID
            let idempotencyKey = uuid()
            let refreshToken = credentials.refreshToken
            let workOS = self.workOS
            let task = Task { @concurrent in
                try await workOS.refresh(refreshToken, idempotencyKey)
            }
            refresh = InFlightRefresh(
                generation: generation,
                id: id,
                task: task
            )
            inFlightRefresh = refresh
        }

        do {
            let replacement = try await refresh.task.value
            guard credentialGeneration == refresh.generation else {
                return currentStatus
            }
            if inFlightRefresh?.id != refresh.id {
                if case let .credentials(currentCredentials) = state,
                   currentCredentials == replacement
                {
                    return .authenticated
                }
                return currentStatus
            }
            guard
                let metadata = try? decodeAccessToken(replacement.accessToken),
                metadata.expiration.timeIntervalSince(now()) > 60
            else {
                inFlightRefresh = nil
                return .configurationFailure
            }
            do {
                try store.replaceCredentials(replacement)
                state = .credentials(replacement)
                inFlightRefresh = nil
                return .authenticated
            } catch {
                state = .pendingPersistence(replacement)
                inFlightRefresh = nil
                return .secureStorageFailure
            }
        } catch let error as WorkOSSessionError {
            guard credentialGeneration == refresh.generation else {
                return currentStatus
            }
            if inFlightRefresh?.id == refresh.id {
                inFlightRefresh = nil
            }
            switch error {
            case .configuration:
                return .configurationFailure
            case .invalidGrant:
                state = .terminalCleanup
                credentialGeneration += 1
                return finishTerminalCleanup()
            case .temporarilyUnavailable:
                return .temporarilyUnavailable
            }
        } catch {
            guard credentialGeneration == refresh.generation else {
                return currentStatus
            }
            if inFlightRefresh?.id == refresh.id {
                inFlightRefresh = nil
            }
            return .temporarilyUnavailable
        }
    }

    func beginLogout() -> AuthenticationStatus {
        switch state {
        case .terminalCleanup:
            return finishTerminalCleanup()
        case .pendingLogoutNeedsCredentialDeletion:
            return finishPendingLogoutCredentialDeletion()
        case .pendingLogoutReady:
            return .pendingLogout
        case .credentials, .pendingPersistence, .restoring, .secureStorageFailure, .signedOut,
             .signingIn, .unrestored:
            break
        }

        credentialGeneration += 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil

        do {
            let existingPendingLogout = try store.loadPendingLogout()
            if existingPendingLogout != nil {
                state = .pendingLogoutNeedsCredentialDeletion
                return finishPendingLogoutCredentialDeletion()
            }

            let storedCredentials = try activeCredentials ?? store.loadCredentials()
            guard let storedCredentials else {
                state = .signedOut
                return .signedOut
            }
            guard
                let metadata = try? decodeAccessToken(storedCredentials.accessToken),
                !metadata.sessionID.isEmpty
            else {
                return .configurationFailure
            }
            try store.replacePendingLogout(
                PendingLogout(sessionID: metadata.sessionID)
            )
            state = .pendingLogoutNeedsCredentialDeletion
            return finishPendingLogoutCredentialDeletion()
        } catch {
            state = .secureStorageFailure
            return .secureStorageFailure
        }
    }

    private var activeCredentials: SessionCredentialRecord? {
        switch state {
        case let .credentials(credentials), let .pendingPersistence(credentials):
            return credentials
        case .pendingLogoutNeedsCredentialDeletion, .pendingLogoutReady, .restoring,
             .secureStorageFailure, .signedOut, .signingIn, .terminalCleanup, .unrestored:
            return nil
        }
    }

    private var currentStatus: AuthenticationStatus {
        switch state {
        case .credentials:
            return .authenticated
        case .pendingLogoutReady:
            return .pendingLogout
        case .restoring, .signingIn, .unrestored:
            return .restoring
        case .signedOut:
            return .signedOut
        case .pendingLogoutNeedsCredentialDeletion, .pendingPersistence, .secureStorageFailure,
             .terminalCleanup:
            return .secureStorageFailure
        }
    }

    private func finishPendingLogoutCredentialDeletion() -> AuthenticationStatus {
        state = .pendingLogoutNeedsCredentialDeletion
        do {
            try store.deleteCredentials()
            state = .pendingLogoutReady
            return .pendingLogout
        } catch {
            return .secureStorageFailure
        }
    }

    private func finishPendingLogout() async -> AuthenticationStatus {
        if case .pendingLogoutNeedsCredentialDeletion = state {
            guard finishPendingLogoutCredentialDeletion() == .pendingLogout else {
                return .secureStorageFailure
            }
        }
        guard case .pendingLogoutReady = state else { return currentStatus }

        let pendingLogout: PendingLogout
        do {
            guard let storedPendingLogout = try store.loadPendingLogout() else {
                state = .secureStorageFailure
                return .secureStorageFailure
            }
            pendingLogout = storedPendingLogout
        } catch {
            state = .secureStorageFailure
            return .secureStorageFailure
        }

        return await completeRemoteLogout(pendingLogout)
    }

    private func finishUnpersistedPendingLogout() async -> AuthenticationStatus {
        guard let pendingLogout = unpersistedPendingLogout else {
            return .secureStorageFailure
        }

        do {
            try store.deleteCredentials()
        } catch {
            return .secureStorageFailure
        }

        return await completeRemoteLogout(pendingLogout)
    }

    private func completeRemoteLogout(
        _ pendingLogout: PendingLogout
    ) async -> AuthenticationStatus {
        do {
            try await workOS.logout(pendingLogout)
        } catch {
            return .pendingLogout
        }

        do {
            try store.deletePendingLogout()
            unpersistedPendingLogout = nil
            state = .signedOut
            return .signedOut
        } catch {
            state = .secureStorageFailure
            return .secureStorageFailure
        }
    }

    private func finishTerminalCleanup() -> AuthenticationStatus {
        state = .terminalCleanup
        do {
            try store.deleteCredentials()
            state = .signedOut
            return .signedOut
        } catch {
            return .secureStorageFailure
        }
    }

    private func resetSignInIfNeeded() {
        guard case .signingIn = state else { return }
        state = .signedOut
    }

    private nonisolated static func authorizationCode(
        from callbackURL: URL,
        request: WorkOSAuthorizationRequest
    ) throws -> String {
        guard
            request.callbackMatcher.matches(callbackURL),
            callbackURL.fragment == nil,
            let queryItems = URLComponents(
                url: callbackURL,
                resolvingAgainstBaseURL: false
            )?.queryItems,
            Set(queryItems.map(\.name)).count == queryItems.count,
            queryItems.contains(where: { $0.name == "error" }) == false,
            let code = singleQueryValue(named: "code", in: queryItems),
            let state = singleQueryValue(named: "state", in: queryItems),
            state == request.state
        else {
            throw WorkOSSessionError.configuration
        }
        return code
    }

    private nonisolated static func singleQueryValue(
        named name: String,
        in queryItems: [URLQueryItem]
    ) -> String? {
        let matchingItems = queryItems.filter { $0.name == name }
        guard
            matchingItems.count == 1,
            let value = matchingItems[0].value,
            !value.isEmpty
        else {
            return nil
        }
        return value
    }
}

extension AccessTokenMetadata {
    nonisolated static func decode(_ accessToken: String) throws -> Self {
        let segments = accessToken.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3 else { throw DecodingFailure() }

        var payload = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let paddingCount = (4 - payload.count % 4) % 4
        payload.append(String(repeating: "=", count: paddingCount))
        guard let data = Data(base64Encoded: payload) else {
            throw DecodingFailure()
        }
        let claims: Claims
        do {
            claims = try JSONDecoder().decode(Claims.self, from: data)
        } catch {
            throw DecodingFailure()
        }
        guard claims.exp.isFinite, claims.exp > 0, !claims.sid.isEmpty else {
            throw DecodingFailure()
        }
        return Self(
            expiration: Date(timeIntervalSince1970: claims.exp),
            sessionID: claims.sid
        )
    }

    struct DecodingFailure: Error {}

    private nonisolated struct Claims: Decodable {
        let exp: TimeInterval
        let sid: String
    }
}
