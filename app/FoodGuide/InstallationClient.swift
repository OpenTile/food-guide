import ComposableArchitecture
import Foundation

@DependencyClient
nonisolated struct InstallationMarkerClient {
    var exists: @Sendable () throws -> Bool
    var markInstalled: @Sendable () throws -> Void
}

extension InstallationMarkerClient: DependencyKey {
    static var liveValue: Self {
        let marker = UserDefaultsInstallationMarker()
        return Self(
            exists: marker.exists,
            markInstalled: marker.markInstalled
        )
    }
}

extension InstallationClient: DependencyKey {
    static var liveValue: Self {
        .firstInstall(
            marker: InstallationMarkerClient.liveValue,
            sessionStore: SessionStoreClient.liveValue,
            legacyTokenStorage: TokenStorageClient.liveValue
        )
    }
}

extension InstallationClient {
    static func firstInstall(
        marker: InstallationMarkerClient,
        sessionStore: SessionStoreClient,
        legacyTokenStorage: TokenStorageClient
    ) -> Self {
        Self(
            prepare: {
                guard try !marker.exists() else { return }
                try sessionStore.deleteCredentials()
                try sessionStore.deletePendingLogout()
                try legacyTokenStorage.delete()
                try marker.markInstalled()
            }
        )
    }
}

private nonisolated struct UserDefaultsInstallationMarker: Sendable {
    private let key = "workos-installation-marker-v1"

    func exists() -> Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    func markInstalled() {
        UserDefaults.standard.set(true, forKey: key)
    }
}
