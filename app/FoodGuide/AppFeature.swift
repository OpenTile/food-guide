import ComposableArchitecture

@Reducer
struct AppFeature {
    @ObservableState
    struct State: Equatable {
        enum Screen: Equatable {
            case launching
            case main
            case onboarding
            case signedOut
            case unavailable
        }

        var entries = EntriesFeature.State()
        var errorMessage: String?
        var isSigningIn = false
        var screen = Screen.launching
        var tokenInput = ""

        var canContinue: Bool {
            bearerToken != nil
        }

        var bearerToken: BearerToken? {
            BearerToken(tokenInput)
        }
    }

    enum Action {
        case authenticationRestored(AuthenticationStatus)
        case continueButtonTapped
        case entries(EntriesFeature.Action)
        case signInButtonTapped
        case signInFinished(AuthenticationSignInResult)
        case storedTokenFound
        case storedTokenMissing
        case task
        case tokenInputChanged(String)
        case tokenLoadFailed
        case tokenSaveFailed
        case tokenSaved
    }

    @Dependency(AuthenticationClient.self) private var authentication
    @Dependency(TokenStorageClient.self) private var tokenStorage

    var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .authenticationRestored(let status):
                state.errorMessage = nil
                switch status {
                case .authenticated:
                    state.screen = .main
                case .restoring:
                    state.screen = .launching
                case .signedOut:
                    state.screen = .signedOut
                case .configurationFailure, .pendingLogout, .secureStorageFailure,
                     .temporarilyUnavailable:
                    state.screen = .unavailable
                }
                return .none

            case .continueButtonTapped:
                guard let token = state.bearerToken else { return .none }
                return .run { [tokenStorage] send in
                    do {
                        try tokenStorage.save(token)
                        await send(.tokenSaved)
                    } catch {
                        await send(.tokenSaveFailed)
                    }
                }

            case .entries:
                return .none

            case .signInButtonTapped:
                guard state.screen == .signedOut, !state.isSigningIn else {
                    return .none
                }
                state.errorMessage = nil
                state.isSigningIn = true
                return .run { [authentication] send in
                    await send(.signInFinished(authentication.signIn()))
                }

            case .signInFinished(let result):
                state.isSigningIn = false
                switch result {
                case .authenticated:
                    state.errorMessage = nil
                    state.screen = .main
                case .cancelled:
                    state.errorMessage = nil
                    state.screen = .signedOut
                case .failed:
                    state.errorMessage = "Could not sign in. Try again."
                    state.screen = .signedOut
                case .unavailable:
                    state.errorMessage = "Could not sign in. Try again."
                    state.screen = .unavailable
                }
                return .none

            case .storedTokenFound:
                state.errorMessage = nil
                state.screen = .main
                return .none

            case .storedTokenMissing:
                state.errorMessage = nil
                state.screen = .onboarding
                return .none

            case .task:
                guard state.screen == .launching else { return .none }
                return .run { [authentication] send in
                    await send(.authenticationRestored(authentication.restore()))
                }

            case .tokenInputChanged(let token):
                state.errorMessage = nil
                state.tokenInput = token
                return .none

            case .tokenLoadFailed:
                state.errorMessage = "Couldn’t read the saved token. Enter it again."
                state.screen = .onboarding
                return .none

            case .tokenSaveFailed:
                state.errorMessage = "Couldn’t save the token securely. Try again."
                return .none

            case .tokenSaved:
                state.errorMessage = nil
                state.screen = .main
                state.tokenInput = ""
                return .none
            }
        }
        Scope(state: \.entries, action: \.entries) {
            EntriesFeature()
        }
    }
}
