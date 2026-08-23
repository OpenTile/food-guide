import ComposableArchitecture
import Foundation
import WorkOS

nonisolated struct WorkOSAuthorizationRequest:
    CustomDebugStringConvertible,
    CustomReflectable,
    Sendable
{
    let authorizationURL: URL
    let callbackMatcher: AuthenticationSessionCallbackMatcher
    let codeVerifier: String
    let state: String

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }

    var debugDescription: String {
        "WorkOSAuthorizationRequest(<redacted>)"
    }
}

/// The only native interface that knows WorkOS request shapes.
@DependencyClient
nonisolated struct WorkOSSessionClient {
    var createAuthorizationRequest: @Sendable () throws -> WorkOSAuthorizationRequest
    var exchangeAuthorizationCode: @Sendable (
        _ code: String,
        _ codeVerifier: String
    ) async throws -> SessionCredentialRecord
    var logout: @Sendable (_ pendingLogout: PendingLogout) async throws -> Void
    var refresh: @Sendable (
        _ refreshToken: String,
        _ idempotencyKey: UUID
    ) async throws -> SessionCredentialRecord
}

extension WorkOSSessionClient {
    typealias DataForRequest = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias OpenLogoutURL = @Sendable (URL) async throws -> URL

    nonisolated static func live(
        configuration: WorkOSConfiguration,
        dataForRequest: @escaping DataForRequest = { try await URLSession.shared.data(for: $0) },
        openLogoutURL: @escaping OpenLogoutURL = { _ in
            throw WorkOSSessionError.configuration
        }
    ) -> Self {
        let publicClient = PublicClient(clientID: configuration.clientID)
        return Self(
            createAuthorizationRequest: {
                do {
                    let request = try publicClient.getAuthorizationUrlWithPKCE(
                        redirectUri: configuration.callbackURL.absoluteString,
                        screenHint: "sign-in"
                    )
                    return WorkOSAuthorizationRequest(
                        authorizationURL: request.url,
                        callbackMatcher: configuration.authenticationSessionCallbackMatcher,
                        codeVerifier: request.codeVerifier,
                        state: request.state
                    )
                } catch {
                    throw WorkOSSessionError.configuration
                }
            },
            exchangeAuthorizationCode: { code, codeVerifier in
                do {
                    let response = try await publicClient.authenticateWithCode(
                        code: code,
                        codeVerifier: codeVerifier
                    )
                    guard
                        let credentials = SessionCredentialRecord(
                            accessToken: response.accessToken,
                            refreshToken: response.refreshToken
                        )
                    else {
                        throw WorkOSSessionError.configuration
                    }
                    return credentials
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as WorkOSSessionError {
                    throw error
                } catch {
                    throw WorkOSSessionError.temporarilyUnavailable
                }
            },
            logout: { pendingLogout in
                var components = URLComponents()
                components.scheme = "https"
                components.host = "api.workos.com"
                components.path = "/user_management/sessions/logout"
                components.queryItems = [
                    URLQueryItem(name: "session_id", value: pendingLogout.sessionID),
                    URLQueryItem(
                        name: "return_to",
                        value: configuration.callbackURL.absoluteString
                    ),
                ]
                guard let url = components.url else {
                    throw WorkOSSessionError.configuration
                }
                do {
                    let callbackURL = try await openLogoutURL(url)
                    guard callbackURL == configuration.callbackURL else {
                        throw WorkOSSessionError.configuration
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as WorkOSSessionError {
                    throw error
                } catch {
                    throw WorkOSSessionError.temporarilyUnavailable
                }
            },
            refresh: { refreshToken, idempotencyKey in
                do {
                    let url = URL(
                        string: "https://api.workos.com/user_management/authenticate"
                    )!
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.httpBody = try JSONEncoder().encode(
                        RefreshRequest(
                            clientID: configuration.clientID,
                            refreshToken: refreshToken
                        )
                    )
                    request.setValue(
                        "application/json",
                        forHTTPHeaderField: "Content-Type"
                    )
                    request.setValue(
                        idempotencyKey.uuidString,
                        forHTTPHeaderField: "Idempotency-Key"
                    )

                    let (data, response) = try await dataForRequest(request)
                    guard let response = response as? HTTPURLResponse else {
                        throw WorkOSSessionError.temporarilyUnavailable
                    }
                    if response.statusCode == 429 || response.statusCode >= 500 {
                        throw WorkOSSessionError.temporarilyUnavailable
                    }
                    guard 200..<300 ~= response.statusCode else {
                        let providerError = try? JSONDecoder().decode(
                            ProviderErrorResponse.self,
                            from: data
                        )
                        if providerError?.identifier == "invalid_grant" {
                            throw WorkOSSessionError.invalidGrant
                        }
                        throw WorkOSSessionError.configuration
                    }
                    let refreshResponse: RefreshResponse
                    do {
                        refreshResponse = try JSONDecoder().decode(
                            RefreshResponse.self,
                            from: data
                        )
                    } catch {
                        throw WorkOSSessionError.configuration
                    }
                    guard
                        let credentials = SessionCredentialRecord(
                            accessToken: refreshResponse.accessToken,
                            refreshToken: refreshResponse.refreshToken
                        )
                    else {
                        throw WorkOSSessionError.configuration
                    }
                    return credentials
                } catch let error as WorkOSSessionError {
                    throw error
                } catch {
                    throw WorkOSSessionError.temporarilyUnavailable
                }
            }
        )
    }
}

extension WorkOSSessionClient {
    nonisolated static var unavailable: Self {
        Self(
            createAuthorizationRequest: { throw WorkOSSessionError.configuration },
            exchangeAuthorizationCode: { _, _ in throw WorkOSSessionError.configuration },
            logout: { _ in throw WorkOSSessionError.configuration },
            refresh: { _, _ in throw WorkOSSessionError.configuration }
        )
    }
}

private nonisolated struct RefreshRequest: Encodable {
    let clientID: String
    let grantType = "refresh_token"
    let refreshToken: String

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case grantType = "grant_type"
        case refreshToken = "refresh_token"
    }
}

private nonisolated struct RefreshResponse: Decodable {
    let accessToken: String
    let refreshToken: String

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
    }
}

private nonisolated struct ProviderErrorResponse: Decodable {
    let code: String?
    let error: String?

    var identifier: String? {
        code ?? error
    }
}

nonisolated enum WorkOSSessionError: Error, Equatable, Sendable {
    case configuration
    case invalidGrant
    case temporarilyUnavailable
}
