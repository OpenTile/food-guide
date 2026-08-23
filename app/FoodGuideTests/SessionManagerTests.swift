import CustomDump
import Foundation
import Synchronization
import Testing
@testable import FoodGuide

struct SessionManagerTests {
    private enum TestFailure: Error {
        case secureStorage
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

    @Test
    func restoreWithoutCredentialsIsSignedOut() async {
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            )
        )

        let status = await manager.restore()
        expectNoDifference(status, AuthenticationStatus.signedOut)
    }

    @Test
    func pendingLogoutBlocksRestorationWithoutExposingItsIdentifier() async {
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { PendingLogout(sessionID: "session-secret") },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            )
        )

        let status = await manager.restore()
        expectNoDifference(status, AuthenticationStatus.pendingLogout)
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { credentials },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                },
                replacePendingLogout: { _ in }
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { stored },
                loadPendingLogout: { nil },
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                },
                replacePendingLogout: { _ in }
            ),
            workOS: WorkOSSessionClient(
                createAuthorizationRequest: { throw WorkOSSessionError.configuration },
                exchangeAuthorizationCode: { _, _ in
                    throw WorkOSSessionError.configuration
                },
                logoutURL: { _ in throw WorkOSSessionError.configuration },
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            ),
            workOS: WorkOSSessionClient(
                createAuthorizationRequest: { throw WorkOSSessionError.configuration },
                exchangeAuthorizationCode: { _, _ in
                    throw WorkOSSessionError.configuration
                },
                logoutURL: { _ in throw WorkOSSessionError.configuration },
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
            store: SessionStoreClient(
                deleteCredentials: {
                    events.withLock { $0.append("delete-credentials") }
                },
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { nil },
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            )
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { credentials },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            ),
            workOS: WorkOSSessionClient(
                createAuthorizationRequest: { throw WorkOSSessionError.configuration },
                exchangeAuthorizationCode: { _, _ in
                    throw WorkOSSessionError.configuration
                },
                logoutURL: { _ in throw WorkOSSessionError.configuration },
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { credentials },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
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
    func featureFacingClientRestoresWithoutExposingCredentials() async {
        let manager = SessionManager(
            installation: InstallationClient(prepare: {}),
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            )
        )
        let client = AuthenticationClient.sessionManager(manager)

        let status = await client.restore()

        expectNoDifference(status, AuthenticationStatus.signedOut)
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { stored },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in
                    let attempt = persistenceAttempts.withLock {
                        $0 += 1
                        return $0
                    }
                    if attempt == 1 {
                        throw TestFailure.secureStorage
                    }
                },
                replacePendingLogout: { _ in }
            ),
            workOS: WorkOSSessionClient(
                createAuthorizationRequest: { throw WorkOSSessionError.configuration },
                exchangeAuthorizationCode: { _, _ in
                    throw WorkOSSessionError.configuration
                },
                logoutURL: { _ in throw WorkOSSessionError.configuration },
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
            store: SessionStoreClient(
                deleteCredentials: {},
                deletePendingLogout: {},
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { credentials in
                    writes.withLock { $0.append(credentials) }
                },
                replacePendingLogout: { _ in }
            ),
            workOS: WorkOSSessionClient(
                createAuthorizationRequest: { throw WorkOSSessionError.configuration },
                exchangeAuthorizationCode: { _, _ in
                    throw WorkOSSessionError.configuration
                },
                logoutURL: { _ in throw WorkOSSessionError.configuration },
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
        expectNoDifference(refreshStatus, AuthenticationStatus.signedOut)
        expectNoDifference(writes.withLock { $0 }, [])
    }
}
