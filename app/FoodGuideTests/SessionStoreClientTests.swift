import CustomDump
import Foundation
import Security
import Testing
@testable import FoodGuide

@Suite(.serialized)
struct SessionStoreClientTests {
    @Test
    func addsAndRestoresTheCompleteCredentialRecord() throws {
        let store = SessionStoreClient.keychain(
            service: "com.opentile.FoodGuideTests.SessionStore.add"
        )
        try? store.deleteCredentials()
        defer { try? store.deleteCredentials() }
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )

        try store.replaceCredentials(credentials)

        expectNoDifference(try store.loadCredentials(), credentials)
    }

    @Test
    func atomicallyReplacesTheCompleteCredentialRecord() throws {
        let store = SessionStoreClient.keychain(
            service: "com.opentile.FoodGuideTests.SessionStore.replace"
        )
        try? store.deleteCredentials()
        defer { try? store.deleteCredentials() }
        let original = try #require(
            SessionCredentialRecord(
                accessToken: "original-access-secret",
                refreshToken: "original-refresh-secret"
            )
        )
        let replacement = try #require(
            SessionCredentialRecord(
                accessToken: "replacement-access-secret",
                refreshToken: "replacement-refresh-secret"
            )
        )

        try store.replaceCredentials(original)
        try store.replaceCredentials(replacement)

        expectNoDifference(try store.loadCredentials(), replacement)
    }

    @Test
    func deletesCredentialsIdempotently() throws {
        let store = SessionStoreClient.keychain(
            service: "com.opentile.FoodGuideTests.SessionStore.delete"
        )
        try? store.deleteCredentials()
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        try store.replaceCredentials(credentials)

        try store.deleteCredentials()
        try store.deleteCredentials()

        expectNoDifference(try store.loadCredentials(), nil)
    }

    @Test
    func pendingLogoutIsStoredSeparatelyFromCredentials() throws {
        let store = SessionStoreClient.keychain(
            service: "com.opentile.FoodGuideTests.SessionStore.pending"
        )
        try? store.deleteCredentials()
        try? store.deletePendingLogout()
        defer {
            try? store.deleteCredentials()
            try? store.deletePendingLogout()
        }
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        let pendingLogout = PendingLogout(sessionID: "session-secret")

        try store.replaceCredentials(credentials)
        try store.replacePendingLogout(pendingLogout)
        try store.deleteCredentials()

        expectNoDifference(try store.loadCredentials(), nil)
        expectNoDifference(try store.loadPendingLogout(), pendingLogout)
    }

    @Test
    func credentialRecordIsDeviceOnlyAndNotSynchronizable() throws {
        let service = "com.opentile.FoodGuideTests.SessionStore.attributes"
        let store = SessionStoreClient.keychain(service: service)
        try? store.deleteCredentials()
        defer { try? store.deleteCredentials() }
        let credentials = try #require(
            SessionCredentialRecord(
                accessToken: "access-secret",
                refreshToken: "refresh-secret"
            )
        )
        try store.replaceCredentials(credentials)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        var item: CFTypeRef?

        let status = SecItemCopyMatching(query as CFDictionary, &item)
        let attributes = try #require(item as? [String: Any])

        expectNoDifference(status, errSecSuccess)
        expectNoDifference(
            attributes[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )
        expectNoDifference(
            (attributes[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue,
            false
        )
    }
}
