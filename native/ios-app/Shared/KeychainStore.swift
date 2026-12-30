import Foundation
import Security

/// Generic-password Keychain items for Sidepass (ThisDeviceOnly).
///
/// The app and its Share Extension are two bundles, and a Keychain item belongs to one
/// bundle unless it is in a shared access group. Android has one app, so a share from another
/// app signs with the same key and checks the same pins as the app itself. Here both bundles
/// list `sharedGroup` in `keychain-access-groups`, items are written there, and an item an
/// older build wrote in the app's own group moves there the first time either bundle reads it.
/// The extension lists the app's group too, so a share before the app is next opened finds the
/// old sender key, and PCs do not see a changed key.
enum KeychainStore {
    /// Named after the app's first name, and kept: the keys on installed phones are filed
    /// under it.
    static let service = "org.bledrop.secrettest"

    /// The team prefix and the group both bundles' entitlements list.
    /// The team prefix comes from the signing (`AppIdentifierPrefix` in both Info.plists, set
    /// by Xcode), so a build signed by any team shares between app and extension. Unsigned
    /// simulator builds have none.
    static let sharedGroup = (Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String ?? "")
        + "org.bledrop.nearlink.shared"

    static func load(account: String) -> Data? {
        if let data = copy(account: account, group: sharedGroup) { return data }
        // Written before the group existed, or by a build signed without it.
        guard let data = copy(account: account, group: nil) else { return nil }
        if (try? add(account: account, data: data, group: sharedGroup)) != nil {
            deleteOne(account: account, group: nil, except: sharedGroup)
        }
        return data
    }

    static func save(account: String, data: Data) throws {
        delete(account: account)
        do {
            try add(account: account, data: data, group: sharedGroup)
        } catch let error as NSError where error.code == Int(errSecMissingEntitlement) {
            // Unsigned simulator builds have no access groups at all.
            try add(account: account, data: data, group: nil)
        }
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func copy(account: String, group: String?) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    private static func add(account: String, data: Data, group: String?) throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Keychain save failed (\(status))"]
            )
        }
    }

    /// Removes the copies of `account` outside `except`, once it is safely in `except`.
    private static func deleteOne(account: String, group: String?, except: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let found = items as? [[String: Any]]
        else { return }
        for item in found {
            guard let other = item[kSecAttrAccessGroup as String] as? String, other != except else { continue }
            let one: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: other,
            ]
            SecItemDelete(one as CFDictionary)
        }
    }
}
