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

nonisolated enum AuthenticationSignInResult: Equatable, Sendable {
    case authenticated
    case cancelled
    case failed
    case unavailable
}

/// The feature-facing interface for the native authentication session.
@DependencyClient
nonisolated struct AuthenticationClient {
    var restore: @Sendable () async -> AuthenticationStatus = { .signedOut }
    var refresh: @Sendable () async -> AuthenticationStatus = { .signedOut }
    var signIn: @Sendable () async -> AuthenticationSignInResult = { .failed }
    var signOut: @Sendable () async -> AuthenticationStatus = { .signedOut }
}

extension AuthenticationClient: DependencyKey {
    static var liveValue: Self {
        #if DEBUG
        let browser = AuthenticationBrowserClient.live
        let configuration = AppConfiguration.stagingWorkOS
        let manager = SessionManager(
            installation: InstallationClient.liveValue,
            store: SessionStoreClient.liveValue,
            browser: browser,
            workOS: .live(
                configuration: configuration,
                openLogoutURL: { url in
                    try await browser.authenticate(
                        url,
                        configuration.authenticationSessionCallbackMatcher
                    )
                }
            )
        )
        return .sessionManager(manager)
        #else
        return Self(
            restore: { .configurationFailure },
            refresh: { .configurationFailure },
            signIn: { .failed },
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
            signIn: { await manager.signIn() },
            signOut: { await manager.beginLogout() }
        )
    }
}
