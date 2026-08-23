import CustomDump
import Foundation
import Synchronization
import Testing
@testable import FoodGuide

struct SessionManagerTests {
    private enum TestFailure: Error {
        case secureStorage
    }

    enum RestorationResult: Sendable {
        case missingCredentials
        case secureStorageFailure
    }

    private struct RefreshInvocation: Equatable {
        let idempotencyKey: UUID
        let refreshToken: String
    }

    private actor RefreshGate {
        private var callCount = 0
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var startContinuations: [CheckedContinuation<Void, Never>] = []

        func open() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }

        func run() async {
            callCount += 1
            startContinuations.forEach { $0.resume() }
            startContinuations.removeAll()
            await withCheckedContinuation { releaseContinuation = $0 }
        }

        func startedCallCount() -> Int {
            callCount
        }

        func waitUntilStarted() async {
            guard callCount == 0 else { return }
            await withCheckedContinuation { startContinuations.append($0) }
        }
    }

    private func sessionStore(
        deleteCredentials: @escaping @Sendable () throws -> Void = {},
        deletePendingLogout: @escaping @Sendable () throws -> Void = {},
        loadCredentials: @escaping @Sendable () throws -> SessionCredentialRecord? = { nil },
        loadPendingLogout: @escaping @Sendable () throws -> PendingLogout? = { nil },
        replaceCredentials: @escaping @Sendable (SessionCredentialRecord) throws -> Void = { _ in },
        replacePendingLogout: @escaping @Sendable (PendingLogout) throws -> Void = { _ in }
    ) -> SessionStoreClient {
        SessionStoreClient(
            deleteCredentials: deleteCredentials,
            deletePendingLogout: deletePendingLogout,
            loadCredentials: loadCredentials,
            loadPendingLogout: loadPendingLogout,
            replaceCredentials: replaceCredentials,
            replacePendingLogout: replacePendingLogout
        )
    }

    private func workOS(
        createAuthorizationRequest: @escaping @Sendable () throws -> WorkOSAuthorizationRequest = {
            throw WorkOSSessionError.configuration
        },
        exchangeAuthorizationCode: @escaping @Sendable (
            String,
            String
        ) async throws -> SessionCredentialRecord = { _, _ in
            throw WorkOSSessionError.configuration
        },
        logout: @escaping @Sendable (PendingLogout) async throws -> Void = { _ in
            throw WorkOSSessionError.configuration
        },
        refresh: @escaping @Sendable (String, UUID) async throws -> SessionCredentialRecord = {
            _, _ in throw WorkOSSessionError.configuration
        }
    ) -> WorkOSSessionClient {
        WorkOSSessionClient(
            createAuthorizationRequest: createAuthorizationRequest,
            exchangeAuthorizationCode: exchangeAuthorizationCode,
            logout: logout,
            refresh: refresh
        )
    }

    @Test
    func restoreWithoutCredentialsIsSignedOut() async {
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore()
        )

        let status = await manager.restore()
        expectNoDifference(status, AuthenticationStatus.signedOut)
    }

    @Test
    func pendingLogoutBlocksRestorationWithoutExposingItsIdentifier() async {
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadPendingLogout: { PendingLogout(sessionID: "session-secret") },
            )
        )

        let status = await manager.restore()
        expectNoDifference(status, AuthenticationStatus.pendingLogout)
    }

    @Test
    func pendingLogoutRestorationRetriesCredentialDeletionBeforeReturningPending() async {
        let deletionAttempts = Mutex(0)
        let store = sessionStore(
            deleteCredentials: {
                let attempt = deletionAttempts.withLock {
                    $0 += 1
                    return $0
                }
                if attempt == 1 {
                    throw TestFailure.secureStorage
                }
            },
            loadPendingLogout: { PendingLogout(sessionID: "session-secret") }
        )
        let firstManager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: store
        )
        let relaunchedManager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: store
        )

        let failedStatus = await firstManager.restore()
        let recoveredStatus = await relaunchedManager.restore()

        expectNoDifference(failedStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(recoveredStatus, AuthenticationStatus.pendingLogout)
        expectNoDifference(deletionAttempts.withLock { $0 }, 2)
    }

    @Test
    func restoreWithUsableCredentialsIsAuthenticated() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadCredentials: { credentials },
            ),
            now: { now },
            decodeAccessToken: { accessToken in
                expectNoDifference(accessToken, "access-secret")
                return AccessTokenMetadata(
                    expiration: now.addingTimeInterval(61),
                    sessionID: "session-secret"
                )
            }
        )

        let status = await manager.restore()
        expectNoDifference(status, AuthenticationStatus.authenticated)
    }

    @Test(
        arguments: [
            RestorationResult.missingCredentials,
            .secureStorageFailure,
        ]
    )
    func repeatedRestorationDiscardsPreviouslyAuthenticatedCredentials(
        result: RestorationResult
    ) async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let providerCalls = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadCredentials: {
                    switch result {
                    case .missingCredentials:
                        return nil
                    case .secureStorageFailure:
                        throw TestFailure.secureStorage
                    }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    providerCalls.withLock { $0 += 1 }
                    return replacement
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(credentials)

        let restorationStatus = await manager.restore()
        let refreshStatus = await manager.refresh()

        switch result {
        case .missingCredentials:
            expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)
            expectNoDifference(refreshStatus, AuthenticationStatus.signedOut)
        case .secureStorageFailure:
            expectNoDifference(restorationStatus, AuthenticationStatus.secureStorageFailure)
            expectNoDifference(refreshStatus, AuthenticationStatus.secureStorageFailure)
        }
        expectNoDifference(providerCalls.withLock { $0 }, 0)
    }

    @Test
    func establishingCredentialsPersistsTheCompletePairBeforeAuthentication() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "new-access-secret",
                refreshToken: "new-refresh-secret"
            )
        )
        let writes = Mutex<[SessionCredentialRecord]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )

        let status = await manager.establish(credentials)

        expectNoDifference(
            writes.withLock { $0 },
            [credentials]
        )
        expectNoDifference(status, AuthenticationStatus.authenticated)
    }

    @Test
    func sessionDiagnosticsDoNotContainCredentialMaterial() throws {
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let pendingLogout = PendingLogout(sessionID: "session-secret")

        let diagnostics = [
            String(reflecting: credentials),
            String(customDumping: credentials),
            String(reflecting: pendingLogout),
            String(customDumping: pendingLogout),
        ].joined(separator: "\n")

        #expect(diagnostics.contains("access-secret") == false)
        #expect(diagnostics.contains("refresh-secret") == false)
        #expect(diagnostics.contains("session-secret") == false)
    }

    @Test
    func restorationRefreshesAtTheSixtySecondBoundaryBeforePublishing() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let idempotencyKey = try #require(
            UUID(uuidString: "00000000-0000-0000-0000-000000000042")
        )
        let stored = try #require(
            SessionCredentialRecord(
                accessToken: "stored-access-secret",
                refreshToken: "stored-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let refreshes = Mutex<[RefreshInvocation]>([])
        let writes = Mutex<[SessionCredentialRecord]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadCredentials: { stored },
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                }
            ),
            workOS: workOS(
                refresh: { refreshToken, key in
                    refreshes.withLock {
                        $0.append(
                            RefreshInvocation(
                                idempotencyKey: key,
                                refreshToken: refreshToken
                            )
                        )
                    }
                    return replacement
                }
            ),
            now: { now },
            uuid: { idempotencyKey },
            decodeAccessToken: { accessToken in
                switch accessToken {
                case "stored-access-secret":
                    return AccessTokenMetadata(
                        expiration: now.addingTimeInterval(60),
                        sessionID: "stored-session-secret"
                    )
                case "replacement-access-secret":
                    return AccessTokenMetadata(
                        expiration: now.addingTimeInterval(120),
                        sessionID: "replacement-session-secret"
                    )
                default:
                    throw WorkOSSessionError.configuration
                }
            }
        )

        let status = await manager.restore()

        expectNoDifference(status, AuthenticationStatus.authenticated)
        expectNoDifference(
            refreshes.withLock { $0 },
            [
                RefreshInvocation(
                    idempotencyKey: idempotencyKey,
                    refreshToken: "stored-refresh-secret"
                )
            ]
        )
        expectNoDifference(writes.withLock { $0 }, [replacement])
    }

    @Test
    func concurrentRefreshCallersShareOneProviderRequest() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stored = try #require(
            SessionCredentialRecord(
                accessToken: "stored-access-secret",
                refreshToken: "stored-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let gate = RefreshGate()
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(),
            workOS: workOS(
                refresh: { _, _ in
                    await gate.run()
                    return replacement
                }
            ),
            now: { now },
            decodeAccessToken: { accessToken in
                let interval: TimeInterval = accessToken == "stored-access-secret" ? 120 : 180
                return AccessTokenMetadata(
                    expiration: now.addingTimeInterval(interval),
                    sessionID: "session-secret"
                )
            }
        )
        let establishedStatus = await manager.establish(stored)
        expectNoDifference(establishedStatus, AuthenticationStatus.authenticated)

        let first = Task { await manager.refresh() }
        await gate.waitUntilStarted()
        let second = Task { await manager.refresh() }
        await Task.yield()
        await Task.yield()
        await gate.open()

        let firstStatus = await first.value
        let secondStatus = await second.value
        let callCount = await gate.startedCallCount()
        expectNoDifference(firstStatus, AuthenticationStatus.authenticated)
        expectNoDifference(secondStatus, AuthenticationStatus.authenticated)
        expectNoDifference(callCount, 1)
    }

    @Test
    func concurrentRestorationCallersShareOneOutcome() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stored = try #require(
            SessionCredentialRecord(
                accessToken: "stored-access-secret",
                refreshToken: "stored-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let gate = RefreshGate()
        let storageReads = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadCredentials: {
                    let read = storageReads.withLock {
                        $0 += 1
                        return $0
                    }
                    guard read == 1 else {
                        throw TestFailure.secureStorage
                    }
                    return stored
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    await gate.run()
                    return replacement
                }
            ),
            now: { now },
            decodeAccessToken: { accessToken in
                let interval: TimeInterval = accessToken == stored.accessToken ? 60 : 180
                return AccessTokenMetadata(
                    expiration: now.addingTimeInterval(interval),
                    sessionID: "session-secret"
                )
            }
        )

        let first = Task { await manager.restore() }
        await gate.waitUntilStarted()
        let second = Task { await manager.restore() }
        await Task.yield()
        await Task.yield()
        await gate.open()

        let firstStatus = await first.value
        let secondStatus = await second.value
        let providerCalls = await gate.startedCallCount()
        expectNoDifference(firstStatus, AuthenticationStatus.authenticated)
        expectNoDifference(secondStatus, AuthenticationStatus.authenticated)
        expectNoDifference(storageReads.withLock { $0 }, 1)
        expectNoDifference(providerCalls, 1)
    }

    @Test
    func concurrentRefreshCallersSharePersistenceFailure() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stored = try #require(
            SessionCredentialRecord(
                accessToken: "stored-access-secret",
                refreshToken: "stored-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let gate = RefreshGate()
        let persistenceAttempts = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                replaceCredentials: { _ in
                    let attempt = persistenceAttempts.withLock {
                        $0 += 1
                        return $0
                    }
                    if attempt > 1 {
                        throw TestFailure.secureStorage
                    }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    await gate.run()
                    return replacement
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(stored)

        let first = Task { await manager.refresh() }
        await gate.waitUntilStarted()
        let second = Task { await manager.refresh() }
        await Task.yield()
        await Task.yield()
        await gate.open()

        let firstStatus = await first.value
        let secondStatus = await second.value
        expectNoDifference(firstStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(secondStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(persistenceAttempts.withLock { $0 }, 2)
    }

    @Test
    func logoutPersistsPendingIdentifierBeforeDeletingCredentials() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let events = Mutex<[String]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                deleteCredentials: {
                    events.withLock { $0.append("delete-credentials") }
                },
                replaceCredentials: { _ in
                    events.withLock { $0.append("replace-credentials") }
                },
                replacePendingLogout: { _ in
                    events.withLock { $0.append("pending-logout") }
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(credentials)
        events.withLock { $0.removeAll() }

        let status = await manager.beginLogout()

        expectNoDifference(
            events.withLock { $0 },
            ["pending-logout", "delete-credentials"]
        )
        expectNoDifference(status, AuthenticationStatus.pendingLogout)
    }

    @Test
    func restorationReportsSecureStorageFailureWithoutTechnicalDetails() async {
        let manager = SessionManager(
            installation: InstallationClient(
                prepare: { throw TestFailure.secureStorage }
            ),
            store: sessionStore()
        )

        let status = await manager.restore()

        expectNoDifference(status, AuthenticationStatus.secureStorageFailure)
    }

    @Test
    func restorationReportsTransientProviderFailureAsUnavailable() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadCredentials: { credentials },
            ),
            workOS: workOS(
                refresh: { _, _ in
                    throw WorkOSSessionError.temporarilyUnavailable
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(60),
                    sessionID: "session-secret"
                )
            }
        )

        let status = await manager.restore()

        expectNoDifference(status, AuthenticationStatus.temporarilyUnavailable)
    }

    @Test
    func restorationReportsProviderContractFailureAsConfigurationFailure() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadCredentials: { credentials },
            ),
            workOS: .unavailable,
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(60),
                    sessionID: "session-secret"
                )
            }
        )

        let status = await manager.restore()

        expectNoDifference(status, AuthenticationStatus.configurationFailure)
    }

    @Test
    func invalidGrantDeletionFailureBlocksRefreshUntilCleanupSucceeds() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let deleteAttempts = Mutex(0)
        let providerCalls = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                deleteCredentials: {
                    let attempt = deleteAttempts.withLock {
                        $0 += 1
                        return $0
                    }
                    if attempt == 1 {
                        throw TestFailure.secureStorage
                    }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    providerCalls.withLock { $0 += 1 }
                    throw WorkOSSessionError.invalidGrant
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(credentials)

        let failedCleanupStatus = await manager.refresh()
        let completedCleanupStatus = await manager.refresh()
        let signedOutStatus = await manager.refresh()

        expectNoDifference(failedCleanupStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(completedCleanupStatus, AuthenticationStatus.signedOut)
        expectNoDifference(signedOutStatus, AuthenticationStatus.signedOut)
        expectNoDifference(providerCalls.withLock { $0 }, 1)
        expectNoDifference(deleteAttempts.withLock { $0 }, 2)
    }

    @Test
    func featureFacingClientRestoresWithoutExposingCredentials() async {
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore()
        )
        let client = AuthenticationClient.sessionManager(manager)

        let status = await client.restore()

        expectNoDifference(status, AuthenticationStatus.signedOut)
    }

    @Test
    func signInPersistsTheCompletePairBeforePublishingAuthentication() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let callbackURL = try #require(
            URL(
                string: "https://food-guide-staging.example.com/auth/callback"
                    + "?code=authorization-secret&state=state-secret"
            )
        )
        let matcher = AuthenticationSessionCallbackMatcher(
            expectedURL: try #require(
                URL(string: "https://food-guide-staging.example.com/auth/callback")
            )
        )
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let events = Mutex<[String]>([])
        let exchangedOriginalMaterial = Mutex(false)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                replaceCredentials: { replacement in
                    expectNoDifference(replacement, credentials)
                    events.withLock { $0.append("persist") }
                }
            ),
            browser: AuthenticationBrowserClient(
                authenticate: { authorizationURL, callbackMatcher in
                    expectNoDifference(
                        authorizationURL,
                        URL(string: "https://api.workos.com/user_management/authorize")
                    )
                    #expect(
                        callbackMatcher.matches(
                            URL(
                                string: "https://food-guide-staging.example.com/auth/callback"
                            )!
                        )
                    )
                    events.withLock { $0.append("browser") }
                    return callbackURL
                }
            ),
            workOS: workOS(
                createAuthorizationRequest: {
                    WorkOSAuthorizationRequest(
                        authorizationURL: try #require(
                            URL(
                                string: "https://api.workos.com/user_management/authorize"
                            )
                        ),
                        callbackMatcher: matcher,
                        codeVerifier: "verifier-secret",
                        state: "state-secret"
                    )
                },
                exchangeAuthorizationCode: { code, verifier in
                    exchangedOriginalMaterial.withLock {
                        $0 = code == "authorization-secret"
                            && verifier == "verifier-secret"
                    }
                    events.withLock { $0.append("exchange") }
                    return credentials
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        let client = AuthenticationClient.sessionManager(manager)
        let restorationStatus = await client.restore()
        expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)

        let result = await client.signIn()

        expectNoDifference(result, AuthenticationSignInResult.authenticated)
        #expect(exchangedOriginalMaterial.withLock { $0 })
        expectNoDifference(events.withLock { $0 }, ["browser", "exchange", "persist"])
    }

    @Test
    func signInRejectsDuplicateCodeParametersBeforeExchange() async throws {
        let callbackURL = try #require(
            URL(
                string: "https://food-guide-staging.example.com/auth/callback"
                    + "?code=authorization-secret&code&state=state-secret"
            )
        )
        let matcher = AuthenticationSessionCallbackMatcher(
            expectedURL: try #require(
                URL(string: "https://food-guide-staging.example.com/auth/callback")
            )
        )
        let exchangeCalls = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(),
            browser: AuthenticationBrowserClient(
                authenticate: { _, _ in callbackURL }
            ),
            workOS: workOS(
                createAuthorizationRequest: {
                    WorkOSAuthorizationRequest(
                        authorizationURL: try #require(
                            URL(
                                string: "https://api.workos.com/user_management/authorize"
                            )
                        ),
                        callbackMatcher: matcher,
                        codeVerifier: "verifier-secret",
                        state: "state-secret"
                    )
                },
                exchangeAuthorizationCode: { _, _ in
                    exchangeCalls.withLock { $0 += 1 }
                    throw WorkOSSessionError.configuration
                }
            )
        )
        let client = AuthenticationClient.sessionManager(manager)
        let restorationStatus = await client.restore()
        expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)

        let result = await client.signIn()

        expectNoDifference(result, AuthenticationSignInResult.failed)
        expectNoDifference(exchangeCalls.withLock { $0 }, 0)
    }

    private enum InvalidCallback: CaseIterable, Sendable {
        case wrongScheme
        case wrongHost
        case wrongPort
        case wrongPath
        case missingCode
        case missingState
        case emptyCode
        case wrongState
        case duplicateCode
        case duplicateState
        case duplicateExtraParameter
        case providerError
        case fragment

        var pathAndQuery: String {
            switch self {
            case .wrongScheme:
                return "http://food-guide-staging.example.com/auth/callback?code=code&state=state"
            case .wrongHost:
                return "https://other.example.com/auth/callback?code=code&state=state"
            case .wrongPort:
                return "https://food-guide-staging.example.com:8443/auth/callback?code=code&state=state"
            case .wrongPath:
                return "https://food-guide-staging.example.com/auth/other?code=code&state=state"
            case .missingCode:
                return "https://food-guide-staging.example.com/auth/callback?state=state"
            case .missingState:
                return "https://food-guide-staging.example.com/auth/callback?code=code"
            case .emptyCode:
                return "https://food-guide-staging.example.com/auth/callback?code=&state=state"
            case .wrongState:
                return "https://food-guide-staging.example.com/auth/callback?code=code&state=other"
            case .duplicateCode:
                return "https://food-guide-staging.example.com/auth/callback?code=one&code=two&state=state"
            case .duplicateState:
                return "https://food-guide-staging.example.com/auth/callback?code=code&state=one&state=two"
            case .duplicateExtraParameter:
                return "https://food-guide-staging.example.com/auth/callback?code=code&state=state&extra=one&extra=two"
            case .providerError:
                return "https://food-guide-staging.example.com/auth/callback?error=access_denied&state=state"
            case .fragment:
                return "https://food-guide-staging.example.com/auth/callback?code=code&state=state#fragment"
            }
        }
    }

    @Test(arguments: InvalidCallback.allCases)
    private func signInRejectsMalformedOrMismatchedCallback(
        _ callback: InvalidCallback
    ) async throws {
        let callbackURL = try #require(URL(string: callback.pathAndQuery))
        let matcher = AuthenticationSessionCallbackMatcher(
            expectedURL: try #require(
                URL(string: "https://food-guide-staging.example.com/auth/callback")
            )
        )
        let exchangeCalls = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(),
            browser: AuthenticationBrowserClient(
                authenticate: { _, _ in callbackURL }
            ),
            workOS: workOS(
                createAuthorizationRequest: {
                    WorkOSAuthorizationRequest(
                        authorizationURL: try #require(
                            URL(
                                string: "https://api.workos.com/user_management/authorize"
                            )
                        ),
                        callbackMatcher: matcher,
                        codeVerifier: "verifier-secret",
                        state: "state"
                    )
                },
                exchangeAuthorizationCode: { _, _ in
                    exchangeCalls.withLock { $0 += 1 }
                    throw WorkOSSessionError.configuration
                }
            )
        )
        let client = AuthenticationClient.sessionManager(manager)
        let restorationStatus = await client.restore()
        expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)

        let result = await client.signIn()

        expectNoDifference(result, AuthenticationSignInResult.failed)
        expectNoDifference(exchangeCalls.withLock { $0 }, 0)
    }

    @Test
    func cancelledSignInReturnsSignedOutAndTheNextAttemptUsesFreshMaterial() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let callbackBase = try #require(
            URL(string: "https://food-guide-staging.example.com/auth/callback")
        )
        let matcher = AuthenticationSessionCallbackMatcher(expectedURL: callbackBase)
        let browserCalls = Mutex(0)
        let exchangedFreshMaterial = Mutex(false)
        let requestCalls = Mutex(0)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(),
            browser: AuthenticationBrowserClient(
                authenticate: { _, _ in
                    let call = browserCalls.withLock {
                        $0 += 1
                        return $0
                    }
                    if call == 1 {
                        throw CancellationError()
                    }
                    return try #require(
                        URL(
                            string: callbackBase.absoluteString
                                + "?code=authorization-secret&state=state-2"
                        )
                    )
                }
            ),
            workOS: workOS(
                createAuthorizationRequest: {
                    let call = requestCalls.withLock {
                        $0 += 1
                        return $0
                    }
                    return WorkOSAuthorizationRequest(
                        authorizationURL: try #require(
                            URL(
                                string: "https://api.workos.com/user_management/authorize"
                            )
                        ),
                        callbackMatcher: matcher,
                        codeVerifier: "verifier-\(call)",
                        state: "state-\(call)"
                    )
                },
                exchangeAuthorizationCode: { code, verifier in
                    exchangedFreshMaterial.withLock {
                        $0 = code == "authorization-secret" && verifier == "verifier-2"
                    }
                    return credentials
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        let client = AuthenticationClient.sessionManager(manager)
        let restorationStatus = await client.restore()
        expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)

        let cancelled = await client.signIn()
        let authenticated = await client.signIn()

        expectNoDifference(cancelled, AuthenticationSignInResult.cancelled)
        expectNoDifference(authenticated, AuthenticationSignInResult.authenticated)
        expectNoDifference(requestCalls.withLock { $0 }, 2)
        expectNoDifference(browserCalls.withLock { $0 }, 2)
        #expect(exchangedFreshMaterial.withLock { $0 })
    }

    @Test
    func exchangeFailureLeavesTheSessionSignedOut() async throws {
        let callbackBase = try #require(
            URL(string: "https://food-guide-staging.example.com/auth/callback")
        )
        let matcher = AuthenticationSessionCallbackMatcher(expectedURL: callbackBase)
        let persistenceCalls = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                replaceCredentials: { _ in
                    persistenceCalls.withLock { $0 += 1 }
                }
            ),
            browser: AuthenticationBrowserClient(
                authenticate: { _, _ in
                    try #require(
                        URL(
                            string: callbackBase.absoluteString
                                + "?code=authorization-secret&state=state-secret"
                        )
                    )
                }
            ),
            workOS: workOS(
                createAuthorizationRequest: {
                    WorkOSAuthorizationRequest(
                        authorizationURL: try #require(
                            URL(
                                string: "https://api.workos.com/user_management/authorize"
                            )
                        ),
                        callbackMatcher: matcher,
                        codeVerifier: "verifier-secret",
                        state: "state-secret"
                    )
                },
                exchangeAuthorizationCode: { _, _ in
                    throw WorkOSSessionError.temporarilyUnavailable
                }
            )
        )
        let client = AuthenticationClient.sessionManager(manager)
        let restorationStatus = await client.restore()
        expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)

        let result = await client.signIn()
        let status = await client.refresh()

        expectNoDifference(result, AuthenticationSignInResult.failed)
        expectNoDifference(status, AuthenticationStatus.signedOut)
        expectNoDifference(persistenceCalls.withLock { $0 }, 0)
    }

    @Test
    func failedRefreshPersistenceRetriesTheNewPairWithoutRefreshingAgain() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stored = try #require(
            SessionCredentialRecord(
                accessToken: "stored-access-secret",
                refreshToken: "stored-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let persistenceAttempts = Mutex(0)
        let providerCalls = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                loadCredentials: { stored },
                replaceCredentials: { _ in
                    let attempt = persistenceAttempts.withLock {
                        $0 += 1
                        return $0
                    }
                    if attempt == 1 {
                        throw TestFailure.secureStorage
                    }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    providerCalls.withLock { $0 += 1 }
                    return replacement
                }
            ),
            now: { now },
            decodeAccessToken: { accessToken in
                let interval: TimeInterval = accessToken == "stored-access-secret" ? 120 : 180
                return AccessTokenMetadata(
                    expiration: now.addingTimeInterval(interval),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.restore()

        let failedStatus = await manager.refresh()
        let recoveredStatus = await manager.refresh()

        expectNoDifference(failedStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(recoveredStatus, AuthenticationStatus.authenticated)
        expectNoDifference(providerCalls.withLock { $0 }, 1)
        expectNoDifference(persistenceAttempts.withLock { $0 }, 2)
    }

    @Test
    func expiredPendingPersistenceRefreshesAgainBeforePublishing() async throws {
        let initialNow = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Mutex(initialNow)
        let stored = try #require(
            SessionCredentialRecord(
                accessToken: "stored-access-secret",
                refreshToken: "stored-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let renewed = try #require(
            SessionCredentialRecord(
                accessToken: "renewed-access-secret",
                refreshToken: "renewed-refresh-secret"
            )
        )
        let failedReplacementWrite = Mutex(false)
        let providerRefreshTokens = Mutex<[String]>([])
        let writes = Mutex<[SessionCredentialRecord]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                    if credentials == replacement {
                        let shouldFail = failedReplacementWrite.withLock {
                            guard !$0 else { return false }
                            $0 = true
                            return true
                        }
                        if shouldFail {
                            throw TestFailure.secureStorage
                        }
                    }
                }
            ),
            workOS: workOS(
                refresh: { refreshToken, _ in
                    providerRefreshTokens.withLock { $0.append(refreshToken) }
                    return refreshToken == stored.refreshToken ? replacement : renewed
                }
            ),
            now: { clock.withLock { $0 } },
            decodeAccessToken: { accessToken in
                let expiration: Date
                switch accessToken {
                case replacement.accessToken:
                    expiration = initialNow.addingTimeInterval(120)
                case renewed.accessToken:
                    expiration = initialNow.addingTimeInterval(600)
                default:
                    expiration = initialNow.addingTimeInterval(180)
                }
                return AccessTokenMetadata(
                    expiration: expiration,
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(stored)

        let failedStatus = await manager.refresh()
        clock.withLock { $0 = initialNow.addingTimeInterval(180) }
        let recoveredStatus = await manager.refresh()

        expectNoDifference(failedStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(recoveredStatus, AuthenticationStatus.authenticated)
        expectNoDifference(
            providerRefreshTokens.withLock { $0 },
            [stored.refreshToken, replacement.refreshToken]
        )
        expectNoDifference(
            writes.withLock { $0 },
            [stored, replacement, replacement, renewed]
        )
    }

    @Test
    func refreshResultArrivingAfterLogoutCannotRestoreCredentials() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stored = try #require(
            SessionCredentialRecord(
                accessToken: "stored-access-secret",
                refreshToken: "stored-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let gate = RefreshGate()
        let writes = Mutex<[SessionCredentialRecord]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    await gate.run()
                    return replacement
                }
            ),
            now: { now },
            decodeAccessToken: { accessToken in
                let interval: TimeInterval = accessToken == "stored-access-secret" ? 120 : 180
                return AccessTokenMetadata(
                    expiration: now.addingTimeInterval(interval),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(stored)
        writes.withLock { $0.removeAll() }
        let refresh = Task { await manager.refresh() }
        await gate.waitUntilStarted()

        let logoutStatus = await manager.beginLogout()
        await gate.open()
        let refreshStatus = await refresh.value

        expectNoDifference(logoutStatus, AuthenticationStatus.pendingLogout)
        expectNoDifference(refreshStatus, AuthenticationStatus.pendingLogout)
        expectNoDifference(writes.withLock { $0 }, [])
    }

    @Test
    func refreshResultArrivingAfterNewSessionCannotReplaceIt() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let original = try #require(
            SessionCredentialRecord(
                accessToken: "original-access-secret",
                refreshToken: "original-refresh-secret"
            )
        )
        let established = try #require(
            SessionCredentialRecord(
                accessToken: "established-access-secret",
                refreshToken: "established-refresh-secret"
            )
        )
        let staleRefresh = try #require(
            SessionCredentialRecord(
                accessToken: "stale-access-secret",
                refreshToken: "stale-refresh-secret"
            )
        )
        let gate = RefreshGate()
        let writes = Mutex<[SessionCredentialRecord]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    await gate.run()
                    return staleRefresh
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(original)
        let refresh = Task { await manager.refresh() }
        await gate.waitUntilStarted()

        let establishStatus = await manager.establish(established)
        await gate.open()
        let refreshStatus = await refresh.value

        expectNoDifference(establishStatus, AuthenticationStatus.authenticated)
        expectNoDifference(refreshStatus, AuthenticationStatus.authenticated)
        expectNoDifference(writes.withLock { $0 }, [original, established])
    }

    @Test
    func refreshFailureArrivingAfterNewSessionCannotDeleteIt() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let original = try #require(
            SessionCredentialRecord(
                accessToken: "original-access-secret",
                refreshToken: "original-refresh-secret"
            )
        )
        let established = try #require(
            SessionCredentialRecord(
                accessToken: "established-access-secret",
                refreshToken: "established-refresh-secret"
            )
        )
        let gate = RefreshGate()
        let deletes = Mutex(0)
        let writes = Mutex<[SessionCredentialRecord]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                deleteCredentials: { deletes.withLock { $0 += 1 } },
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    await gate.run()
                    throw WorkOSSessionError.invalidGrant
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(original)
        let refresh = Task { await manager.refresh() }
        await gate.waitUntilStarted()

        let establishStatus = await manager.establish(established)
        await gate.open()
        let refreshStatus = await refresh.value

        expectNoDifference(establishStatus, AuthenticationStatus.authenticated)
        expectNoDifference(refreshStatus, AuthenticationStatus.authenticated)
        expectNoDifference(deletes.withLock { $0 }, 0)
        expectNoDifference(writes.withLock { $0 }, [original, established])
    }

    @Test
    func pendingLogoutBlocksRefreshWhenCredentialDeletionFails() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )
        let pendingLogout = Mutex<PendingLogout?>(nil)
        let deletionAttempts = Mutex(0)
        let providerCalls = Mutex(0)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                deleteCredentials: {
                    deletionAttempts.withLock { $0 += 1 }
                    throw TestFailure.secureStorage
                },
                loadPendingLogout: { pendingLogout.withLock { $0 } },
                replacePendingLogout: { pending in
                    pendingLogout.withLock { $0 = pending }
                }
            ),
            workOS: workOS(
                refresh: { _, _ in
                    providerCalls.withLock { $0 += 1 }
                    return replacement
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        _ = await manager.establish(credentials)

        let logoutStatus = await manager.beginLogout()
        let refreshStatus = await manager.refresh()

        expectNoDifference(logoutStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(refreshStatus, AuthenticationStatus.secureStorageFailure)
        expectNoDifference(deletionAttempts.withLock { $0 }, 2)
        expectNoDifference(providerCalls.withLock { $0 }, 0)
    }

    @Test
    func failedSignInPersistenceCleansUpWithoutPublishingCredentials() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let callbackURL = try #require(
            URL(
                string: "https://food-guide-staging.example.com/auth/callback"
                    + "?code=authorization-secret&state=state-secret"
            )
        )
        let matcher = AuthenticationSessionCallbackMatcher(
            expectedURL: try #require(
                URL(string: "https://food-guide-staging.example.com/auth/callback")
            )
        )
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let pendingLogouts = Mutex<[PendingLogout]>([])
        let events = Mutex<[String]>([])
        let storedPendingLogout = Mutex<PendingLogout?>(nil)
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                deleteCredentials: {
                    events.withLock { $0.append("delete-credentials") }
                },
                deletePendingLogout: {
                    events.withLock { $0.append("delete-pending-logout") }
                    storedPendingLogout.withLock { $0 = nil }
                },
                loadPendingLogout: { storedPendingLogout.withLock { $0 } },
                replaceCredentials: { _ in
                    events.withLock { $0.append("persist-credentials") }
                    throw TestFailure.secureStorage
                },
                replacePendingLogout: { pendingLogout in
                    events.withLock { $0.append("persist-pending-logout") }
                    pendingLogouts.withLock { $0.append(pendingLogout) }
                    storedPendingLogout.withLock { $0 = pendingLogout }
                }
            ),
            browser: AuthenticationBrowserClient(
                authenticate: { _, _ in callbackURL }
            ),
            workOS: workOS(
                createAuthorizationRequest: {
                    WorkOSAuthorizationRequest(
                        authorizationURL: try #require(
                            URL(
                                string: "https://api.workos.com/user_management/authorize"
                            )
                        ),
                        callbackMatcher: matcher,
                        codeVerifier: "verifier-secret",
                        state: "state-secret"
                    )
                },
                exchangeAuthorizationCode: { _, _ in credentials },
                logout: { _ in
                    events.withLock { $0.append("provider-logout") }
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "new-session-secret"
                )
            }
        )
        let client = AuthenticationClient.sessionManager(manager)
        let restorationStatus = await client.restore()
        expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)

        let signInResult = await client.signIn()

        expectNoDifference(signInResult, AuthenticationSignInResult.failed)
        expectNoDifference(
            events.withLock { $0 },
            [
                "persist-credentials",
                "persist-pending-logout",
                "delete-credentials",
                "provider-logout",
                "delete-pending-logout",
            ]
        )
        expectNoDifference(
            pendingLogouts.withLock { $0 },
            [PendingLogout(sessionID: "new-session-secret")]
        )
        #expect(storedPendingLogout.withLock { $0 } == nil)
    }

    @Test
    func failedPendingMarkerWriteStillAttemptsSignInCleanup() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let callbackBase = try #require(
            URL(string: "https://food-guide-staging.example.com/auth/callback")
        )
        let callbackURL = try #require(
            URL(
                string: callbackBase.absoluteString
                    + "?code=authorization-secret&state=state-secret"
            )
        )
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let events = Mutex<[String]>([])
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: sessionStore(
                deleteCredentials: {
                    events.withLock { $0.append("delete-credentials") }
                },
                deletePendingLogout: {
                    events.withLock { $0.append("delete-pending-logout") }
                },
                replaceCredentials: { _ in
                    events.withLock { $0.append("persist-credentials") }
                    throw TestFailure.secureStorage
                },
                replacePendingLogout: { _ in
                    events.withLock { $0.append("persist-pending-logout") }
                    throw TestFailure.secureStorage
                }
            ),
            browser: AuthenticationBrowserClient(
                authenticate: { _, _ in callbackURL }
            ),
            workOS: workOS(
                createAuthorizationRequest: {
                    WorkOSAuthorizationRequest(
                        authorizationURL: try #require(
                            URL(
                                string: "https://api.workos.com/user_management/authorize"
                            )
                        ),
                        callbackMatcher: AuthenticationSessionCallbackMatcher(
                            expectedURL: callbackBase
                        ),
                        codeVerifier: "verifier-secret",
                        state: "state-secret"
                    )
                },
                exchangeAuthorizationCode: { _, _ in credentials },
                logout: { _ in
                    events.withLock { $0.append("provider-logout") }
                }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "new-session-secret"
                )
            }
        )
        let client = AuthenticationClient.sessionManager(manager)
        _ = await client.restore()

        let result = await client.signIn()

        expectNoDifference(result, AuthenticationSignInResult.failed)
        expectNoDifference(
            events.withLock { $0 },
            [
                "persist-credentials",
                "persist-pending-logout",
                "delete-credentials",
                "provider-logout",
                "delete-pending-logout",
            ]
        )
    }
}
