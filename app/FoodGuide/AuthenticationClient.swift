import ComposableArchitecture

/// Credential-free session states that features can safely present.
nonisolated enum AuthenticationStatus: Equatable, Sendable {
    case restoring
    case signedOut
    case authenticated
    case temporarilyUnavailable
    case configurationFailure
    case secureStorageFailure
    case pendingLogout
}

/// The feature-facing interface for the native authentication session.
@DependencyClient
nonisolated struct AuthenticationClient {
    var restore: @Sendable () async -> AuthenticationStatus = { .signedOut }
    var refresh: @Sendable () async -> AuthenticationStatus = { .signedOut }
    var signOut: @Sendable () async -> AuthenticationStatus = { .signedOut }
}

extension AuthenticationClient: DependencyKey {
    static var liveValue: Self {
        #if DEBUG
        let manager = SessionManager(
            installation: InstallationClient.liveValue,
            store: SessionStoreClient.liveValue,
            workOS: .live(configuration: AppConfiguration.stagingWorkOS)
        )
        return .sessionManager(manager)
        #else
        return Self(
            restore: { .configurationFailure },
            refresh: { .configurationFailure },
            signOut: { .configurationFailure }
        )
        #endif
    }
}

extension AuthenticationClient {
    nonisolated static func sessionManager(_ manager: SessionManager) -> Self {
        Self(
            restore: { await manager.restore() },
            refresh: { await manager.refresh() },
            signOut: { await manager.beginLogout() }
        )
    }
}
