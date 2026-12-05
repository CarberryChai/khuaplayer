import Foundation
import Security

protocol ServerCredentialStoring: Sendable {
    func save(_ credentials: ServerCredentials, forServerID id: UUID) throws
    func load(forServerID id: UUID) -> ServerCredentials
    func delete(forServerID id: UUID)
}

struct KeychainServerCredentialStore: ServerCredentialStoring {
    private let service: String

    init(service: String = "app.khuaplayer.KhuaMobile.servers") {
        self.service = service
    }

    func save(_ credentials: ServerCredentials, forServerID id: UUID) throws {
        if credentials.isGuest && credentials.password.isEmpty && credentials.domain.isEmpty {
            delete(forServerID: id)
            return
        }
        let encoded = try JSONEncoder().encode(credentials)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: id.uuidString
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: encoded,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData] = encoded
            insert[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
            }
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func load(forServerID id: UUID) -> ServerCredentials {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: id.uuidString,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let creds = try? JSONDecoder().decode(ServerCredentials.self, from: data)
        else {
            return ServerCredentials()
        }
        return creds
    }

    func delete(forServerID id: UUID) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: id.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}
