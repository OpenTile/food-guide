import ComposableArchitecture
import Foundation
import Security

extension SessionStoreClient: DependencyKey {
    static var liveValue: Self {
        .keychain(service: Bundle.main.bundleIdentifier ?? "FoodGuide")
    }
}

extension SessionStoreClient {
    static func keychain(service: String) -> Self {
        let store = KeychainSessionStore(service: service)
        return Self(
            deleteCredentials: store.deleteCredentials,
            deletePendingLogout: store.deletePendingLogout,
            loadCredentials: store.loadCredentials,
            loadPendingLogout: store.loadPendingLogout,
            replaceCredentials: store.replaceCredentials,
            replacePendingLogout: store.replacePendingLogout
        )
    }
}

private nonisolated struct KeychainSessionStore: Sendable {
    private let service: String

    init(service: String) {
        self.service = service
    }

    func deleteCredentials() throws {
        try delete(account: Account.credentials)
    }

    func deletePendingLogout() throws {
        try delete(account: Account.pendingLogout)
    }

    func loadCredentials() throws -> SessionCredentialRecord? {
        try load(SessionCredentialRecord.self, account: Account.credentials)
    }

    func loadPendingLogout() throws -> PendingLogout? {
        try load(PendingLogout.self, account: Account.pendingLogout)
    }

    func replaceCredentials(_ credentials: SessionCredentialRecord) throws {
        try replace(credentials, account: Account.credentials)
    }

    func replacePendingLogout(_ pendingLogout: PendingLogout) throws {
        try replace(pendingLogout, account: Account.pendingLogout)
    }

    private func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainSessionStoreError.operationFailed
        }
    }

    private func load<Value: Decodable>(
        _ type: Value.Type,
        account: String
    ) throws -> Value? {
        var query = baseQuery(account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecItemNotFound:
            return nil
        case errSecSuccess:
            guard let data = item as? Data else {
                throw KeychainSessionStoreError.invalidRecord
            }
            do {
                return try JSONDecoder().decode(type, from: data)
            } catch {
                throw KeychainSessionStoreError.invalidRecord
            }
        default:
            throw KeychainSessionStoreError.operationFailed
        }
    }

    private func replace<Value: Encodable>(_ value: Value, account: String) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(value)
        } catch {
            throw KeychainSessionStoreError.invalidRecord
        }

        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: data,
        ]
        let query = baseQuery(account: account)
        let status = SecItemUpdate(
            query as CFDictionary,
            attributes as CFDictionary
        )

        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw KeychainSessionStoreError.operationFailed
            }
        } else if status != errSecSuccess {
            throw KeychainSessionStoreError.operationFailed
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private enum Account {
        static let credentials = "workos-session"
        static let pendingLogout = "workos-pending-logout"
    }
}

private nonisolated enum KeychainSessionStoreError: Error {
    case invalidRecord
    case operationFailed
}
