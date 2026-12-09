import Foundation
#if canImport(Security)
import Security
#endif

/// Whether every peer pin has been moved to the after-first-unlock class (`PeerIdentityPinStore.upgradeLegacyAccessibility`
/// finished with nothing left and nothing failed).
///
/// Until it is set, a pin may still sit on the old class and be unreadable on a locked phone; a handshake then keeps the behaviour
/// it had before the move (an unreadable pin counts as none), so that an update installed overnight does not hold a call that had
/// audio. Once it is set, an unreadable pin can only mean "before the first unlock after a restart", and the handshake waits
/// instead of falling back to a key the server supplied (`HandshakeSigningPolicy.pinInput`).
///
/// The flag is a Keychain item of its own, readable after the first unlock (a file of the app would be unreadable while locked).
/// The read is classified (`isDone(status:data:)`): found with the value is done, not found is not done (the window of the update,
/// before the first pass finished), and any other status, a locked Keychain included, is done, i.e. fail closed. The flag and the
/// pins share the after-first-unlock class, so once the move is finished a failed read of the flag means that the phone was not
/// unlocked since a restart, when the pins cannot be read either and a call cannot be signed by this device anyway.
public enum PeerPinMigrationFlag {
    private static let service = "com.bcrypto.qaudion.pinclass"
    private static let account = "migrated"

    public static func isDone() -> Bool {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return isDone(status: status, data: item as? Data)
        #else
        return false
        #endif
    }

    /// The decision from the status of the read alone (pure).
    public static func isDone(status: OSStatus, data: Data?) -> Bool {
        if status == errSecSuccess { return data == Data([1]) }
        if status == errSecItemNotFound { return false }
        return true
    }

    public static func markDone() {
        #if canImport(Security)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        var add = base
        add[kSecValueData as String] = Data([1])
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        _ = SecItemAdd(add as CFDictionary, nil)
        #endif
    }
}
