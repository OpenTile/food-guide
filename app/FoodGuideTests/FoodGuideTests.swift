import ComposableArchitecture
import CustomDump
import Foundation
import Testing
@testable import FoodGuide

struct WorkOSConfigurationTests {
    @Test
    func exposesTypedPublicConfiguration() throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )

        expectNoDifference(configuration.clientID, "client_test")
        expectNoDifference(
            configuration.callbackURL,
            URL(string: "https://food-guide-staging.example.com/auth/callback")
        )
        expectNoDifference(configuration.issuerURL, URL(string: "https://api.workos.com"))
        expectNoDifference(
            configuration.jwksURL,
            URL(string: "https://api.workos.com/sso/jwks/client_test")
        )
    }

    @Test
    func callbackMatchesOnlyTheConfiguredHTTPSLocation() throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let callback = configuration.authenticationSessionCallbackMatcher

        #expect(
            callback.matches(
                URL(
                    string: "https://food-guide-staging.example.com/auth/callback?code=test"
                )!
            )
        )
        #expect(
            callback.matches(
                URL(string: "http://food-guide-staging.example.com/auth/callback")!
            ) == false
        )
        #expect(
            callback.matches(
                URL(string: "https://other.example.com/auth/callback")!
            ) == false
        )
        #expect(
            callback.matches(
                URL(string: "https://food-guide-staging.example.com/auth/other")!
            ) == false
        )
    }
}

struct BearerTokenTests {
    @Test
    func normalizesWhitespace() {
        expectNoDifference(
            BearerToken(" test-token\n"),
            BearerToken("test-token")
        )
    }

    @Test
    func rejectsBlankValue() {
        expectNoDifference(BearerToken(" \n"), nil)
    }
}

@MainActor
struct AppFeatureTests {
    @Test
    func signInPublishesAuthenticatedStateAfterTheSessionManagerFinishes() async throws {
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
            browser: AuthenticationBrowserClient(
                authenticate: { _, _ in callbackURL }
            ),
            workOS: WorkOSSessionClient(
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
                logout: { _ in },
                refresh: { _, _ in credentials }
            ),
            now: { now },
            decodeAccessToken: { _ in
                AccessTokenMetadata(
                    expiration: now.addingTimeInterval(120),
                    sessionID: "session-secret"
                )
            }
        )
        let restorationStatus = await manager.restore()
        expectNoDifference(restorationStatus, AuthenticationStatus.signedOut)
        var state = AppFeature.State()
        state.screen = .signedOut
        let store = TestStore(initialState: state) {
            AppFeature()
        } withDependencies: {
            $0[AuthenticationClient.self] = .sessionManager(manager)
        }

        await store.send(.signInButtonTapped) {
            $0.isSigningIn = true
        }
        await store.receive(\.signInFinished) {
            $0.isSigningIn = false
            $0.screen = .main
        }
    }

    @Test
    func restorationWithoutCredentialsShowsSignedOut() async {
        let store = TestStore(initialState: AppFeature.State()) {
            AppFeature()
        } withDependencies: {
            $0[AuthenticationClient.self].restore = { .signedOut }
        }

        await store.send(.task)
        await store.receive(\.authenticationRestored) {
            $0.screen = .signedOut
        }
    }

    @Test
    func restorationWithCredentialsShowsMain() async {
        let store = TestStore(initialState: AppFeature.State()) {
            AppFeature()
        } withDependencies: {
            $0[AuthenticationClient.self].restore = { .authenticated }
        }

        await store.send(.task)
        await store.receive(\.authenticationRestored) {
            $0.screen = .main
        }
    }

    @Test(
        arguments: [
            AuthenticationStatus.temporarilyUnavailable,
            .configurationFailure,
            .secureStorageFailure,
            .pendingLogout,
        ]
    )
    func restorationFailureDoesNotOfferSignIn(_ status: AuthenticationStatus) async {
        let store = TestStore(initialState: AppFeature.State()) {
            AppFeature()
        } withDependencies: {
            $0[AuthenticationClient.self].restore = { status }
        }

        await store.send(.task)
        await store.receive(\.authenticationRestored) {
            $0.screen = .unavailable
        }
    }

    @Test
    func cancelledSignInReturnsSilentlyToSignedOut() async {
        var state = AppFeature.State()
        state.screen = .signedOut
        let store = TestStore(initialState: state) {
            AppFeature()
        } withDependencies: {
            $0[AuthenticationClient.self].signIn = { .cancelled }
        }

        await store.send(.signInButtonTapped) {
            $0.isSigningIn = true
        }
        await store.receive(\.signInFinished) {
            $0.isSigningIn = false
        }
    }

    @Test
    func failedSignInShowsRecoverableMessage() async {
        var state = AppFeature.State()
        state.screen = .signedOut
        let store = TestStore(initialState: state) {
            AppFeature()
        } withDependencies: {
            $0[AuthenticationClient.self].signIn = { .failed }
        }

        await store.send(.signInButtonTapped) {
            $0.isSigningIn = true
        }
        await store.receive(\.signInFinished) {
            $0.errorMessage = "Could not sign in. Try again."
            $0.isSigningIn = false
        }
    }

    @Test
    func blockedSignInShowsFailureWithoutOfferingAnotherAttempt() async {
        var state = AppFeature.State()
        state.screen = .signedOut
        let store = TestStore(initialState: state) {
            AppFeature()
        } withDependencies: {
            $0[AuthenticationClient.self].signIn = { .unavailable }
        }

        await store.send(.signInButtonTapped) {
            $0.isSigningIn = true
        }
        await store.receive(\.signInFinished) {
            $0.errorMessage = "Could not sign in. Try again."
            $0.isSigningIn = false
            $0.screen = .unavailable
        }
    }
}
