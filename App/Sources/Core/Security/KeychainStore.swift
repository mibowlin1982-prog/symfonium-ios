import Foundation
import Security

/// Credentials stored securely in the iOS Keychain for a `ServerProfile`.
public struct ServerCredentials: Sendable, Codable, Equatable {
    public var username: String
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

/// Errors thrown by `KeychainStore`.
public enum KeychainError: Error, Sendable, Equatable {
    case encodingFailed
    case decodingFailed
    case unhandledStatus(OSStatus)
}

/// Abstraction for loading server credentials (implemented by `KeychainStore` and test doubles).
public protocol ServerCredentialStoring: Sendable {
    func loadCredentials(forServerID serverID: UUID) throws -> ServerCredentials?
}

/// In-memory credential store wrapper used for draft connection tests, folder browsing, and unit tests.
public struct StaticCredentialStore: ServerCredentialStoring, Sendable {
    public let credentials: ServerCredentials?

    public init(_ credentials: ServerCredentials?) {
        self.credentials = credentials
    }

    public func loadCredentials(forServerID serverID: UUID) throws -> ServerCredentials? {
        credentials
    }
}

/// Thread-safe Keychain wrapper using `Security.framework`.
/// All items are stored with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// and are never persisted to `UserDefaults` or SQLite.
public struct KeychainStore: ServerCredentialStoring, Sendable {
    public let service: String

    public init(service: String = "com.symfonium.ios.credentials") {
        self.service = service
    }

    // MARK: - Server Credentials

    public func saveCredentials(_ credentials: ServerCredentials, forServerID serverID: UUID) throws {
        let data = try JSONEncoder().encode(credentials)
        try saveData(data, forAccount: serverAccountKey(serverID))
    }

    public func loadCredentials(forServerID serverID: UUID) throws -> ServerCredentials? {
        guard let data = try loadData(forAccount: serverAccountKey(serverID)) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(ServerCredentials.self, from: data)
        } catch {
            throw KeychainError.decodingFailed
        }
    }

    public func deleteCredentials(forServerID serverID: UUID) throws {
        try deleteData(forAccount: serverAccountKey(serverID))
    }

    // MARK: - Generic String & Data Storage

    public func saveString(_ value: String, forAccount account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }
        try saveData(data, forAccount: account)
    }

    public func loadString(forAccount account: String) throws -> String? {
        guard let data = try loadData(forAccount: account) else {
            return nil
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw KeychainError.decodingFailed
        }
        return string
    }

    public func saveData(_ data: Data, forAccount account: String) throws {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw KeychainError.unhandledStatus(updateStatus)
            }
            return
        }

        throw KeychainError.unhandledStatus(addStatus)
    }

    public func loadData(forAccount account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
        guard let data = result as? Data else {
            throw KeychainError.decodingFailed
        }
        return data
    }

    public func deleteData(forAccount account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    private func serverAccountKey(_ serverID: UUID) -> String {
        "server:\(serverID.uuidString.lowercased())"
    }
}
