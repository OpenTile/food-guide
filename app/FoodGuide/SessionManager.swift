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

    private struct InFlightRefresh {
        let generation: Int
        let id: Int
        let task: Task<SessionCredentialRecord, Error>
    }

    private let installation: InstallationClient
    private let store: SessionStoreClient
    private let workOS: WorkOSSessionClient
    private let now: @Sendable () -> Date
    private let uuid: @Sendable () -> UUID
    private let decodeAccessToken: AccessTokenDecoder
    private var credentials: SessionCredentialRecord?
    private var credentialGeneration = 0
    private var inFlightRefresh: InFlightRefresh?
    private var isPendingLogout = false
    private var needsCredentialDeletion = false
    private var nextRefreshID = 0
    private var pendingPersistence: SessionCredentialRecord?

    init(
        installation: InstallationClient,
        store: SessionStoreClient,
        workOS: WorkOSSessionClient = .unavailable,
        now: @escaping @Sendable () -> Date = Date.init,
        uuid: @escaping @Sendable () -> UUID = UUID.init,
        decodeAccessToken: @escaping AccessTokenDecoder = AccessTokenMetadata.decode
    ) {
        self.installation = installation
        self.store = store
        self.workOS = workOS
        self.now = now
        self.uuid = uuid
        self.decodeAccessToken = decodeAccessToken
    }

    func restore() async -> AuthenticationStatus {
        if needsCredentialDeletion {
            return finishTerminalCleanup()
        }
        if pendingPersistence != nil {
            return await refresh()
        }
        credentialGeneration += 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        credentials = nil
        isPendingLogout = false

        let storedCredentials: SessionCredentialRecord?
        do {
            try installation.prepare()
            if try store.loadPendingLogout() != nil {
                isPendingLogout = true
                credentials = nil
                return .pendingLogout
            }
            isPendingLogout = false
            storedCredentials = try store.loadCredentials()
        } catch {
            return .secureStorageFailure
        }

        guard let storedCredentials else { return .signedOut }
        credentials = storedCredentials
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
        guard !isPendingLogout else { return .pendingLogout }
        guard !needsCredentialDeletion else { return .secureStorageFailure }

        credentialGeneration += 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        pendingPersistence = nil

        do {
            try store.replaceCredentials(credentials)
            self.credentials = credentials
            return .authenticated
        } catch {
            self.credentials = nil
            do {
                try store.replacePendingLogout(
                    PendingLogout(sessionID: metadata.sessionID)
                )
                isPendingLogout = true
            } catch {
                isPendingLogout = false
            }
            return .secureStorageFailure
        }
    }

    func refresh() async -> AuthenticationStatus {
        guard !isPendingLogout else { return .pendingLogout }
        if needsCredentialDeletion {
            return finishTerminalCleanup()
        }
        if let pendingPersistence {
            do {
                try store.replaceCredentials(pendingPersistence)
                credentials = pendingPersistence
                self.pendingPersistence = nil
                return .authenticated
            } catch {
                return .secureStorageFailure
            }
        }
        guard let credentials else { return .signedOut }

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
                return self.credentials == replacement ? .authenticated : currentStatus
            }
            guard
                let metadata = try? decodeAccessToken(replacement.accessToken),
                metadata.expiration > now()
            else {
                inFlightRefresh = nil
                return .configurationFailure
            }
            do {
                try store.replaceCredentials(replacement)
                self.credentials = replacement
                inFlightRefresh = nil
                return .authenticated
            } catch {
                pendingPersistence = replacement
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
                self.credentials = nil
                pendingPersistence = nil
                needsCredentialDeletion = true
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
        if needsCredentialDeletion {
            return finishTerminalCleanup()
        }
        credentialGeneration += 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        pendingPersistence = nil

        do {
            let existingPendingLogout = try store.loadPendingLogout()
            if existingPendingLogout == nil {
                let storedCredentials: SessionCredentialRecord?
                if let credentials {
                    storedCredentials = credentials
                } else {
                    storedCredentials = try store.loadCredentials()
                }
                guard let storedCredentials else { return .signedOut }
                guard
                    let metadata = try? decodeAccessToken(storedCredentials.accessToken),
                    !metadata.sessionID.isEmpty
                else {
                    return .configurationFailure
                }
                try store.replacePendingLogout(
                    PendingLogout(sessionID: metadata.sessionID)
                )
            }
            isPendingLogout = true
            credentials = nil
            try store.deleteCredentials()
            return .pendingLogout
        } catch {
            return .secureStorageFailure
        }
    }

    private var currentStatus: AuthenticationStatus {
        if isPendingLogout { return .pendingLogout }
        if needsCredentialDeletion { return .secureStorageFailure }
        if pendingPersistence != nil { return .secureStorageFailure }
        return credentials == nil ? .signedOut : .authenticated
    }

    private func finishTerminalCleanup() -> AuthenticationStatus {
        credentials = nil
        pendingPersistence = nil
        do {
            try store.deleteCredentials()
            needsCredentialDeletion = false
            return .signedOut
        } catch {
            return .secureStorageFailure
        }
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
