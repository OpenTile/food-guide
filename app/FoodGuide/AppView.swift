import ComposableArchitecture
import SwiftUI

struct AppView: View {
    @Bindable var store: StoreOf<AppFeature>

    var body: some View {
        Group {
            switch store.screen {
            case .launching:
                ProgressView()

            case .main:
                EntriesView(
                    store: store.scope(state: \.entries, action: \.entries)
                )

            case .onboarding:
                onboarding

            case .signedOut:
                signedOut

            case .unavailable:
                unavailable
            }
        }
        .task {
            await store.send(.task).finish()
        }
    }

    private var unavailable: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)

            Text("Food Guide is unavailable")
                .font(.title2.bold())

            Text(store.errorMessage ?? "Try again later.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }

    private var signedOut: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "fork.knife")
                .font(.system(size: 52))
                .foregroundStyle(.tint)

            VStack(spacing: 8) {
                Text("Food Guide")
                    .font(.title.bold())
                Text(
                    "Accept your invitation in your browser, then reopen Food Guide and sign in."
                )
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            if let errorMessage = store.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            }

            Button("Sign in") {
                store.send(.signInButtonTapped)
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.isSigningIn)

            if store.isSigningIn {
                ProgressView()
            }

            Spacer()
        }
        .padding()
    }

    private var onboarding: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "fork.knife")
                .font(.system(size: 52))
                .foregroundStyle(.tint)

            VStack(spacing: 8) {
                Text("Unlock Food Guide")
                    .font(.title.bold())
                Text("Enter the bearer token once. It will be kept securely in this device’s Keychain.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            SecureField(
                "Bearer token",
                text: $store.tokenInput.sending(\.tokenInputChanged)
            )
            .autocorrectionDisabled()
            .textContentType(.password)
            .textFieldStyle(.roundedBorder)
            .textInputAutocapitalization(.never)

            if let errorMessage = store.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            }

            Button("Continue") {
                store.send(.continueButtonTapped)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!store.canContinue)

            Spacer()
        }
        .padding()
    }
}

#Preview {
    AppView(
        store: Store(initialState: AppFeature.State()) {
            AppFeature()
        }
    )
}
