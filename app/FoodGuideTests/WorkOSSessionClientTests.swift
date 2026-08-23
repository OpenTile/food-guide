import CustomDump
import Foundation
import Testing
@testable import FoodGuide

struct WorkOSSessionClientTests {
    private struct LogoutOpenerFailure: CustomStringConvertible, Error, Sendable {
        let description: String
    }

    private actor Capture<Value: Sendable> {
        private var capturedValue: Value?

        func record(_ value: Value) {
            capturedValue = value
        }

        func value() -> Value? {
            capturedValue
        }
    }

    @Test
    func opensLogoutInsideProviderAdapterWithOnlySessionAndReturnCallback() async throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let capture = Capture<URL>()
        let client = WorkOSSessionClient.live(
            configuration: configuration,
            openLogoutURL: {
                await capture.record($0)
                return configuration.callbackURL
            }
        )

        try await client.logout(
            PendingLogout(sessionID: "session-secret")
        )
        let url = try #require(await capture.value())
        let components = try #require(
            URLComponents(url: url, resolvingAgainstBaseURL: false)
        )

        expectNoDifference(components.scheme, "https")
        expectNoDifference(components.host, "api.workos.com")
        expectNoDifference(
            components.path,
            "/user_management/sessions/logout"
        )
        expectNoDifference(
            components.queryItems,
            [
                URLQueryItem(name: "session_id", value: "session-secret"),
                URLQueryItem(
                    name: "return_to",
                    value: "https://food-guide-staging.example.com/auth/callback"
                ),
            ]
        )
    }

    @Test
    func logoutRejectsAnInexactCallback() async throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let client = WorkOSSessionClient.live(
            configuration: configuration,
            openLogoutURL: { _ in
                try #require(
                    URL(
                        string: "https://food-guide-staging.example.com/auth/callback#unexpected"
                    )
                )
            }
        )

        await #expect(throws: WorkOSSessionError.configuration) {
            try await client.logout(PendingLogout(sessionID: "session-secret"))
        }
    }

    @Test
    func logoutSanitizesOpenerErrors() async throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let client = WorkOSSessionClient.live(
            configuration: configuration,
            openLogoutURL: { url in
                throw LogoutOpenerFailure(description: url.absoluteString)
            }
        )

        do {
            try await client.logout(PendingLogout(sessionID: "session-secret"))
            Issue.record("Expected a sanitized logout failure")
        } catch let error as WorkOSSessionError {
            expectNoDifference(error, WorkOSSessionError.temporarilyUnavailable)
            #expect(String(reflecting: error).contains("session-secret") == false)
        } catch {
            Issue.record("Expected a non-sensitive WorkOSSessionError")
        }
    }

    @Test
    func logoutPreservesCancellation() async throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let client = WorkOSSessionClient.live(
            configuration: configuration,
            openLogoutURL: { _ in throw CancellationError() }
        )

        do {
            try await client.logout(PendingLogout(sessionID: "session-secret"))
            Issue.record("Expected logout cancellation")
        } catch is CancellationError {
        } catch {
            Issue.record("Expected cancellation to remain cancellation")
        }
    }

    @Test
    func createsARedactedHostedUIPKCEAuthorizationRequest() throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let client = WorkOSSessionClient.live(configuration: configuration)

        let request = try client.createAuthorizationRequest()
        let components = try #require(
            URLComponents(url: request.authorizationURL, resolvingAgainstBaseURL: false)
        )
        let query = Dictionary(
            uniqueKeysWithValues: try #require(components.queryItems).map {
                ($0.name, $0.value)
            }
        )

        expectNoDifference(query["client_id"], "client_test")
        expectNoDifference(
            query["redirect_uri"],
            "https://food-guide-staging.example.com/auth/callback"
        )
        expectNoDifference(query["response_type"], "code")
        expectNoDifference(query["code_challenge_method"], "S256")
        expectNoDifference(query["screen_hint"], "sign-in")
        #expect(request.codeVerifier.isEmpty == false)
        #expect(request.state.isEmpty == false)

        let diagnostics = String(customDumping: request)
        #expect(diagnostics.contains(request.codeVerifier) == false)
        #expect(diagnostics.contains(request.state) == false)
        #expect(diagnostics.contains(request.authorizationURL.absoluteString) == false)
    }

    @Test
    func refreshUsesThePublicGrantAndReturnsACompleteReplacementPair() async throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let capture = Capture<URLRequest>()
        let client = WorkOSSessionClient.live(
            configuration: configuration,
            dataForRequest: { request in
                await capture.record(request)
                let requestURL = try #require(request.url)
                let response = try #require(
                    HTTPURLResponse(
                        url: requestURL,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: nil
                    )
                )
                return (
                    Data(
                        #"{"access_token":"new-access-secret","refresh_token":"new-refresh-secret"}"#.utf8
                    ),
                    response
                )
            }
        )
        let idempotencyKey = try #require(
            UUID(uuidString: "00000000-0000-0000-0000-000000000042")
        )

        let credentials = try await client.refresh(
            "old-refresh-secret",
            idempotencyKey
        )
        let request = try #require(await capture.value())
        let body = try #require(request.httpBody)
        let json = try #require(
            JSONSerialization.jsonObject(with: body) as? [String: String]
        )

        expectNoDifference(
            request.url,
            URL(string: "https://api.workos.com/user_management/authenticate")
        )
        expectNoDifference(request.httpMethod, "POST")
        expectNoDifference(
            request.value(forHTTPHeaderField: "Idempotency-Key"),
            idempotencyKey.uuidString
        )
        expectNoDifference(
            request.value(forHTTPHeaderField: "Authorization"),
            nil
        )
        expectNoDifference(
            json,
            [
                "client_id": "client_test",
                "grant_type": "refresh_token",
                "refresh_token": "old-refresh-secret",
            ]
        )
        expectNoDifference(
            credentials,
            SessionCredentialRecord(
                accessToken: "new-access-secret",
                refreshToken: "new-refresh-secret"
            )
        )
    }

    @Test
    func malformedSuccessfulRefreshIsAProviderContractFailure() async throws {
        let configuration = try WorkOSConfiguration(
            clientID: "client_test",
            callbackURL: "https://food-guide-staging.example.com/auth/callback",
            issuerURL: "https://api.workos.com",
            jwksURL: "https://api.workos.com/sso/jwks/client_test"
        )
        let client = WorkOSSessionClient.live(
            configuration: configuration,
            dataForRequest: { request in
                let requestURL = try #require(request.url)
                let response = try #require(
                    HTTPURLResponse(
                        url: requestURL,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: nil
                    )
                )
                return (Data(#"{}"#.utf8), response)
            }
        )
        let idempotencyKey = try #require(
            UUID(uuidString: "00000000-0000-0000-0000-000000000042")
        )

        do {
            _ = try await client.refresh(
                "refresh-secret",
                idempotencyKey
            )
            Issue.record("Expected a provider contract failure")
        } catch let error as WorkOSSessionError {
            expectNoDifference(error, WorkOSSessionError.configuration)
        } catch {
            Issue.record("Expected a non-sensitive WorkOSSessionError")
        }
    }
}
