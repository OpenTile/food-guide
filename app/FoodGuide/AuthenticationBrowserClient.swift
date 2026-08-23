import AuthenticationServices
import ComposableArchitecture
import Foundation
import UIKit

/// Opens the system authentication browser without exposing it to feature code.
@DependencyClient
nonisolated struct AuthenticationBrowserClient {
    var authenticate: @MainActor @Sendable (
        _ authorizationURL: URL,
        _ callbackMatcher: AuthenticationSessionCallbackMatcher
    ) async throws -> URL
}

extension AuthenticationBrowserClient {
    nonisolated static var live: Self {
        Self(
            authenticate: { authorizationURL, callbackMatcher in
                guard let anchor = Self.presentationAnchor else {
                    throw AuthenticationBrowserError.unavailable
                }
                return try await AuthenticationBrowserSession(
                    presentationAnchor: anchor
                ).authenticate(
                    using: authorizationURL,
                    callback: callbackMatcher.systemCallback
                )
            }
        )
    }

    nonisolated static var unavailable: Self {
        Self(
            authenticate: { _, _ in
                throw AuthenticationBrowserError.unavailable
            }
        )
    }

    @MainActor
    private static var presentationAnchor: ASPresentationAnchor? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .windows
            .first { $0.isKeyWindow }
    }
}

@MainActor
private final class AuthenticationBrowserSession:
    NSObject,
    ASWebAuthenticationPresentationContextProviding
{
    private let anchor: ASPresentationAnchor
    private var continuation: CheckedContinuation<URL, any Error>?
    private var session: ASWebAuthenticationSession?

    init(presentationAnchor: ASPresentationAnchor) {
        self.anchor = presentationAnchor
    }

    func authenticate(
        using authorizationURL: URL,
        callback: ASWebAuthenticationSession.Callback
    ) async throws -> URL {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                self.continuation = continuation
                let session = ASWebAuthenticationSession(
                    url: authorizationURL,
                    callback: callback
                ) { [weak self] callbackURL, error in
                    Task { @MainActor in
                        self?.complete(callbackURL: callbackURL, error: error)
                    }
                }
                session.presentationContextProvider = self
                self.session = session
                guard session.start() else {
                    complete(
                        callbackURL: nil,
                        error: AuthenticationBrowserError.unavailable
                    )
                    return
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }

    private func cancel() {
        session?.cancel()
        finish(with: .failure(CancellationError()))
    }

    private func complete(callbackURL: URL?, error: (any Error)?) {
        if
            let error = error as? ASWebAuthenticationSessionError,
            error.code == .canceledLogin
        {
            finish(with: .failure(CancellationError()))
        } else if let callbackURL, error == nil {
            finish(with: .success(callbackURL))
        } else {
            finish(with: .failure(AuthenticationBrowserError.unavailable))
        }
    }

    private func finish(with result: Result<URL, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        session = nil
        continuation.resume(with: result)
    }
}

private nonisolated enum AuthenticationBrowserError: Error, Sendable {
    case unavailable
}
