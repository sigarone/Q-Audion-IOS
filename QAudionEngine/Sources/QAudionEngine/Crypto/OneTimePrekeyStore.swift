import Foundation
#if canImport(Security)
import Security
#endif

/// Keychain home for the device's one-time prekeys.
///
/// Its own Keychain service, deliberately not the PSK vault's. That vault is
/// enumerated by name in several places — the exportable-key list, PSK
/// advertising, the settings UI — and none of them filter, so a prekey stored
/// there would show up as if it were a contact key. Worse, the
/// biometric-protection migration walks that same list and would attach a
/// user-presence requirement to keys the WebSocket handler has to read in the
/// background, where there is no user to be present.
///
/// One item per prekey, keyed by id, so consuming one is a single delete and
/// nothing has to rewrite a blob under concurrency.
public struct OneTimePrekeyStore {

    private static let service = "com.bcrypto.qaudion.otp"

    public init() {}

    public enum StoreError: Error {
        case keychain(OSStatus)
        case encoding
    }

    private static func account(_ prekeyId: UInt32) -> String { "otp.\(prekeyId)" }

    public func save(_ prekey: OneTimePrekeyPool.StoredPrekey) throws {
        guard let blob = try? JSONEncoder().encode(prekey) else { throw StoreError.encoding }
        let account = Self.account(prekey.prekeyId)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = blob
        // AfterFirstUnlockThisDeviceOnly: the pool is topped up and a prekey is read by a first message also while the phone is
        // locked (a push or a background refresh), where WhenUnlocked made the add fail with -25308. ThisDeviceOnly stays: a
        // prekey must never ride an iCloud backup to another device, or "one-time" stops being true.
        add[kSecAttrAccessible as String] = KeychainAccessibilityPolicy.secAttrAccessible(for: .oneTimePrekey)
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
    }

    public func load(prekeyId: UInt32) -> OneTimePrekeyPool.StoredPrekey? {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account(prekeyId),
        ]
        var query = base
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let attrs = out as? [String: Any],
              let data = attrs[kSecValueData as String] as? Data,
              let prekey = try? JSONDecoder().decode(OneTimePrekeyPool.StoredPrekey.self, from: data) else { return nil }
        // An item written before the class change moves to the new class on its first successful read, value untouched.
        KeychainAccessibilityMigration.upgradeIfNeeded(
            attributes: attrs, baseQuery: base, category: .oneTimePrekey, tag: "OneTimePrekeyStore")
        return prekey
    }

    /// Moves every prekey still on the legacy class to the class a fresh one gets, with the attribute-only update that `load`
    /// applies to the one it reads, so the prekeys that no message has named yet move as well and a locked-phone read finds them.
    /// Runs only while protected data is available, one pass at a time, and no more once a pass finished with the phone still
    /// unlocked and nothing failed. Nothing is deleted or re-added.
    /// - Returns: the number of prekeys moved by this call.
    @discardableResult
    public func upgradeLegacyAccessibility(protectedData: ProtectedDataFlag = .shared) -> Int {
        guard protectedData.isAvailable, Self.legacyClassPass.begin() else { return 0 }
        var finished = false
        defer { Self.legacyClassPass.end(finished: finished) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound {
            finished = protectedData.isAvailable
            return 0
        }
        guard status == errSecSuccess, let results = items as? [[String: Any]] else { return 0 }
        var moved = 0, left = 0, failed = 0
        for attrs in results {
            guard let account = attrs[kSecAttrAccount as String] as? String else { continue }
            let outcome = KeychainAccessibilityMigration.upgradeIfNeeded(
                attributes: attrs,
                baseQuery: [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: Self.service,
                    kSecAttrAccount as String: account,
                ],
                category: .oneTimePrekey, tag: "OneTimePrekeyStore")
            switch outcome {
            case .unchanged: break
            case .upgraded: moved += 1
            case .leftForUser: left += 1
            case .failed: failed += 1
            }
        }
        if moved + left + failed > 0 {
            print("[OneTimePrekeyStore] class pass moved=\(moved) left=\(left) failed=\(failed) of=\(results.count)")
        }
        finished = failed == 0 && protectedData.isAvailable
        return moved
    }

    /// State of `upgradeLegacyAccessibility` for this process: one pass at a time, none after a finished one.
    private static let legacyClassPass = LegacyClassPass()

    private final class LegacyClassPass: @unchecked Sendable {
        private let lock = NSLock()
        private var running = false
        private var done = false

        func begin() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !running, !done else { return false }
            running = true
            return true
        }

        func end(finished: Bool) {
            lock.lock(); defer { lock.unlock() }
            running = false
            if finished { done = true }
        }
    }

    /// Delete after use. One-time means one time: a prekey that survives its
    /// own message is just a short-lived long-term key.
    public func delete(prekeyId: UInt32) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account(prekeyId),
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// How many prekeys this device still holds privately.
    ///
    /// This is the local count, which is the only one anybody can see: the
    /// server exposes a pool size in the upload response and nowhere else.
    public func count() -> Int {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return 0 }
        return items.count
    }

    /// Drop everything — used when the identity changes, since a prekey signed
    /// by a key that no longer exists can never be verified by anyone.
    public func deleteAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
