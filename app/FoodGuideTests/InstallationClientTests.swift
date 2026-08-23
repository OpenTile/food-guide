import CustomDump
import Synchronization
import Testing
@testable import FoodGuide

struct InstallationClientTests {
    @Test
    func firstInstallDeletesOrphanedAndLegacyCredentialsBeforeMarkingInstallation() throws {
        let events = Mutex<[String]>([])
        let client = InstallationClient.firstInstall(
            marker: InstallationMarkerClient(
                exists: { false },
                markInstalled: { events.withLock { $0.append("marker") } }
            ),
            sessionStore: SessionStoreClient(
                deleteCredentials: { events.withLock { $0.append("credentials") } },
                deletePendingLogout: { events.withLock { $0.append("pending-logout") } },
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            ),
            legacyTokenStorage: TokenStorageClient(
                delete: { events.withLock { $0.append("legacy-bearer") } },
                load: { nil },
                save: { _ in }
            )
        )

        try client.prepare()

        expectNoDifference(
            events.withLock { $0 },
            ["credentials", "pending-logout", "legacy-bearer", "marker"]
        )
    }

    @Test
    func existingInstallationLeavesEveryCredentialStoreUntouched() throws {
        let events = Mutex<[String]>([])
        let client = InstallationClient.firstInstall(
            marker: InstallationMarkerClient(
                exists: { true },
                markInstalled: { events.withLock { $0.append("marker") } }
            ),
            sessionStore: SessionStoreClient(
                deleteCredentials: { events.withLock { $0.append("credentials") } },
                deletePendingLogout: { events.withLock { $0.append("pending-logout") } },
                loadCredentials: { nil },
                loadPendingLogout: { nil },
                replaceCredentials: { _ in },
                replacePendingLogout: { _ in }
            ),
            legacyTokenStorage: TokenStorageClient(
                delete: { events.withLock { $0.append("legacy-bearer") } },
                load: { nil },
                save: { _ in }
            )
        )

        try client.prepare()

        expectNoDifference(events.withLock { $0 }, [])
    }
}
