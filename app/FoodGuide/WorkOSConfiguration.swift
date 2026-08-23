import AuthenticationServices
import Foundation

/// Public WorkOS values needed to start and verify an AuthKit session.
nonisolated struct WorkOSConfiguration: Equatable, Sendable {
    let clientID: String
    let callbackURL: URL
    let issuerURL: URL
    let jwksURL: URL

    /// Creates the callback matcher used by the authentication browser session.
    var authenticationSessionCallbackMatcher: AuthenticationSessionCallbackMatcher {
        AuthenticationSessionCallbackMatcher(expectedURL: callbackURL)
    }

    init(
        clientID: String,
        callbackURL: String,
        issuerURL: String,
        jwksURL: String
    ) throws {
        guard !clientID.isEmpty else { throw InvalidValue() }

        self.clientID = clientID
        self.callbackURL = try Self.httpsURL(callbackURL)
        self.issuerURL = try Self.httpsURL(issuerURL)
        self.jwksURL = try Self.httpsURL(jwksURL)
    }

    private static func httpsURL(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", url.host != nil else {
            throw InvalidValue()
        }
        return url
    }

    private struct InvalidValue: Error {}
}

/// Matches the registered callback location while allowing its authorization query values.
nonisolated struct AuthenticationSessionCallbackMatcher: Sendable {
    private let expectedURL: URL

    init(expectedURL: URL) {
        self.expectedURL = expectedURL
    }

    /// The system callback to pass when creating `ASWebAuthenticationSession`.
    var systemCallback: ASWebAuthenticationSession.Callback {
        .https(host: expectedURL.host!, path: expectedURL.path)
    }

    /// Returns whether a callback has the configured scheme, host, and path.
    func matches(_ url: URL) -> Bool {
        guard
            let expectedScheme = expectedURL.scheme,
            let expectedHost = expectedURL.host,
            let scheme = url.scheme,
            let host = url.host
        else { return false }

        return scheme.caseInsensitiveCompare(expectedScheme) == .orderedSame
            && host.caseInsensitiveCompare(expectedHost) == .orderedSame
            && url.port == expectedURL.port
            && url.user == expectedURL.user
            && url.password == expectedURL.password
            && url.path == expectedURL.path
    }
}
