import Foundation
#if canImport(Security)
import Security
#endif

/// Phase-10b handshake-signing — Keychain-backed TOFU pin store for peer
/// long-term Ed25519 identity keys (HANDSHAKE-SIGNING-SPEC.md §2 / §5c).
///
/// To verify a peer's handshake signature you need its AUTHENTIC 32-byte
/// long-term Ed25519 identity key. This store implements the Trust-On-First-Use
/// floor: the first valid-signature handshake pins the peer's key; every
/// subsequent handshake MUST match that pin or the verifier fails closed
/// (`identity_key_mismatch` — the MITM / key-swap alarm). The pin is the
/// iOS mirror of Android `PeerTrustRepository.checkOrPinTrust` and Desktop
/// `ContactsStore` TOFU pin.
///
/// **Why a dedicated store** (vs reusing `ContactsStore.pubkey`): `ContactsStore`
/// holds the pubkey only when the QR-pairing flow populated it; it is rewritten
/// on every `upsert` (display-name edits, discover-v2 refresh, …). A TOFU pin
/// MUST be write-once-then-immutable on mismatch, so it lives in its own
/// Keychain item that `pinOrMatch` never overwrites once set. `ContactsStore`
/// remains the SERVER/QR-fetched trust source consulted BEFORE this pin
/// (spec §5c order: pin → server/QR → bundle-key-as-TOFU-candidate).
///
/// **Storage** mirrors `SovereignIdentityManager`'s Keychain pattern exactly:
/// `kSecClassGenericPassword`, accessibility
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (per-device, never synced /
/// never in an iCloud or iTunes backup), service `com.bcrypto.qaudion.peerpins`,
/// account = the peer's `contactId`. The stored value is the RAW 32-byte
/// Ed25519 public key (no base64 — same RAW convention the transcript uses).
///
/// **Additive-safety:** this is a brand-new file with NO references to any
/// existing type; nothing reads or writes these Keychain items today, so it
/// cannot change any current behaviour. It is exercised only once the
/// handshake-signing closures in `QAudionCallIntegration` are wired (which are
/// themselves nil-by-default and only set in `AppState`).
public final class PeerIdentityPinStore {

    /// Outcome of `pinOrMatch` (HANDSHAKE-SIGNING-SPEC.md §2).
    public enum PinResult: Equatable {
        /// No pin existed — the argument key was pinned now (TOFU first contact).
        case pinnedNew
        /// A pin existed and it equals the argument key — the steady-state case.
        case match
        /// A pin existed and it DIFFERS from the argument key — the MITM /
        /// key-swap alarm. The existing pin is left UNCHANGED (never
        /// overwritten); the caller fails the handshake closed.
        case mismatch
    }

    /// Keychain service namespace — distinct from the local-identity service
    /// (`com.bcrypto.qaudion.sovereign`) so peer pins and the local sovereign
    /// identity never collide.
    private static let keychainService = "com.bcrypto.qaudion.peerpins"

    /// Posted when the identity keys known for a peer CHANGED: a pin was replaced (a rotation) or a pin was added for a peer that
    /// already had one (a device added to the peer's account). A live location share with that peer ends when it fires (WIRE_SPEC
    /// 14.6.1 rule 7). `userInfo["contactId"]` is the peer's user id. It carries no key and no content, and nothing else listens for it.
    public static let didChangeNotification = Notification.Name("qaudion.peerIdentityPin.didChange")

    private static func announceChange(contactId: String) {
        NotificationCenter.default.post(name: didChangeNotification, object: nil, userInfo: ["contactId": contactId])
    }

    /// The time that is written as the pinned-at time of a key. Injected for tests; the app uses the system clock.
    private let clock: () -> Date

    public init(clock: @escaping () -> Date = { Date() }) {
        self.clock = clock
    }

    // MARK: - Account keying (D11 per-(peer,device))

    /// The `kSecAttrAccount` for a pin. D11: a pin is keyed per-(peer, deviceId)
    /// so a peer's SECOND device pins as a NEW Keychain entry (`.pinnedNew`)
    /// rather than tripping `.mismatch` against the first device's pin.
    ///
    /// - `deviceId == nil` / empty → the LEGACY bare-`contactId` account (the
    ///   pre-D11 shape). This is BOTH the migration anchor (an existing bare pin
    ///   is read/kept under this account) AND the graceful fallback when the
    ///   server did not stamp `sender_device_id` (legacy caller / pre-Step-1
    ///   envelope) — so a null device id keeps using the legacy single-key pin
    ///   and NEVER manufactures a spurious mismatch.
    /// - `deviceId` non-empty → the composite `"<contactId>|<deviceId>"` account.
    private static func account(_ contactId: String, _ deviceId: String?) -> String {
        if let d = deviceId, !d.isEmpty {
            return contactId + "|" + d
        }
        return contactId
    }

    // MARK: - Read

    /// Return the pinned 32-byte Ed25519 public key for `(contactId, deviceId)`,
    /// or `nil` when no pin exists yet (genuine first contact for THIS device).
    ///
    /// D11 migration: when a per-device pin is absent but `deviceId` is non-nil,
    /// fall back to the LEGACY bare-`contactId` pin (the pre-D11 single-key pin
    /// for the peer's first/legacy device). This stops every existing pin from
    /// reading as "no pin → first contact" the first time a concrete device id is
    /// threaded — which would silently re-TOFU and briefly weaken the pin.
    public func pinnedKey(contactId: String, deviceId: String? = nil) -> Data? {
        if case .found(let key) = lookup(contactId: contactId, deviceId: deviceId) { return key }
        return nil
    }

    /// What a read of a pin found. `unreadable` is a pin that may well exist but cannot be read now (the Keychain is locked, as
    /// before the first unlock after a restart): it is NEVER "absent", and a caller that decides trust must not treat it as such.
    public enum PinLookup: Equatable, Sendable {
        case found(Data)
        case absent
        case unreadable
    }

    /// `pinnedKey` with the outcome kept apart: the exact (peer, device) pin, then (device given) the legacy bare pin.
    public func lookup(contactId: String, deviceId: String? = nil) -> PinLookup {
        guard !contactId.isEmpty else { return .absent }
        switch rawRead(account: Self.account(contactId, deviceId)) {
        case .found(let key): return .found(key)
        case .locked, .unknown: return .unreadable
        case .absent: break
        }
        // Per-device miss → legacy bare-contactId pin (the first/legacy device).
        guard let d = deviceId, !d.isEmpty else { return .absent }
        switch rawRead(account: contactId) {
        case .found(let key): return .found(key)
        case .locked, .unknown: return .unreadable
        case .absent: return .absent
        }
    }

    /// The pin of EXACTLY `(contactId, deviceId)`, with the outcome kept apart (no fallback to the legacy item).
    public func exactLookup(contactId: String, deviceId: String?) -> PinLookup {
        guard !contactId.isEmpty, let d = deviceId, !d.isEmpty else { return .absent }
        switch rawRead(account: Self.account(contactId, d)) {
        case .found(let key): return .found(key)
        case .locked, .unknown: return .unreadable
        case .absent: return .absent
        }
    }

    /// Every pinned key for `contactId`: the legacy bare pin plus each
    /// per-device (`"<contactId>|<deviceId>"`) pin, in no particular order.
    /// Read-only. Empty when the peer has no pin at all (or the Keychain is
    /// locked).
    ///
    /// For callers with no device-id context that need to know whether a
    /// presented key is one this peer has ALREADY proven on any of its
    /// devices (proximity pairing's identity policy): `pinnedKey(contactId:)`
    /// alone reads only the legacy account, so a peer whose pins are all
    /// per-device would look like a first contact.
    public func allPinnedKeys(contactId: String) -> [Data] {
        guard !contactId.isEmpty else { return [] }
        var keys: [Data] = []
        if let legacy = rawPinnedKey(account: contactId) {
            keys.append(legacy)
        }
        let prefix: String = contactId + "|"
        for acct in allAccounts() where acct.hasPrefix(prefix) {
            if let key = rawPinnedKey(account: acct) {
                keys.append(key)
            }
        }
        return keys
    }

    /// Every pinned key of every peer, grouped by the peer id, from ONE enumeration of the Keychain service: the contact list
    /// shows an identity shield per row and must not scan the Keychain once per contact. Read-only; empty when the Keychain is
    /// locked. A per-device account is `"<contactId>|<deviceId>"`, the legacy one the bare `contactId`.
    public func allPinnedKeysByContact() -> [String: [Data]] {
        var out: [String: [Data]] = [:]
        for account in allAccounts() {
            guard let key = rawPinnedKey(account: account), key.count == 32 else { continue }
            let contactId: String = account.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? account
            out[contactId, default: []].append(key)
        }
        return out
    }

    /// One pinned key with the device it belongs to (`deviceId` empty for the legacy bare-`contactId` pin).
    public struct PinnedRow: Equatable, Sendable {
        public let deviceId: String
        public let key: Data
        public init(deviceId: String, key: Data) {
            self.deviceId = deviceId
            self.key = key
        }
    }

    /// The pinned rows of every peer, from ONE enumeration of the Keychain service, grouped by the peer id. Read-only.
    public func allPinnedRowsByContact() -> [String: [PinnedRow]] {
        var out: [String: [PinnedRow]] = [:]
        for account in allAccounts() {
            guard let key = rawPinnedKey(account: account), key.count == 32 else { continue }
            let parts = account.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            let contactId: String = parts.first.map(String.init) ?? account
            let deviceId: String = parts.count > 1 ? String(parts[1]) : ""
            out[contactId, default: []].append(PinnedRow(deviceId: deviceId, key: key))
        }
        return out
    }

    /// The pinned rows of one peer. Read-only.
    public func allPinnedRows(contactId: String) -> [PinnedRow] {
        guard !contactId.isEmpty else { return [] }
        var rows: [PinnedRow] = []
        if let legacy = rawPinnedKey(account: contactId), legacy.count == 32 {
            rows.append(PinnedRow(deviceId: "", key: legacy))
        }
        let prefix: String = contactId + "|"
        for acct in allAccounts() where acct.hasPrefix(prefix) {
            if let key = rawPinnedKey(account: acct), key.count == 32 {
                rows.append(PinnedRow(deviceId: String(acct.dropFirst(prefix.count)), key: key))
            }
        }
        return rows
    }

    private enum RawRead {
        case found(Data)
        case absent
        case locked
        /// Any other status than success, not found and locked: the pin may exist; for a decision of trust it is unreadable.
        case unknown(OSStatus)
    }

    /// Raw single-account Keychain read (no migration fallback). The status is classified: a locked Keychain (-25308) is `locked`,
    /// never `absent`. A pin still on the old class moves to the after-first-unlock class on its first successful read (the
    /// shared attribute-only upgrade: nothing is deleted, the value is untouched).
    private func rawRead(account: String) -> RawRead {
        #if canImport(Security)
        guard !account.isEmpty else { return .absent }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account
        ]
        var query = base
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch KeychainAccessibilityPolicy.classifyRead(status: status) {
        case .found:
            guard let attrs = item as? [String: Any], let data = attrs[kSecValueData as String] as? Data, !data.isEmpty else {
                return .absent
            }
            KeychainAccessibilityMigration.upgradeIfNeeded(
                attributes: attrs, baseQuery: base, category: .peerIdentityPin, tag: "PeerIdentityPinStore",
                extraAttributes: Self.stampIfMissing(attrs))
            return .found(data)
        case .deviceLocked:
            return .locked
        case .absent:
            return .absent
        case .failed(let code):
            // Numbers only: the status code is the whole record of a read that is neither found, absent nor locked.
            print("[PeerIdentityPinStore] read status=\(code)")
            return .unknown(code)
        }
        #else
        return .absent
        #endif
    }

    /// A pin written before the pinned-at time existed has no stamp, and its age is its modification date, which the class update
    /// would reset to now: the same update then writes that date as the stamp, so the age of the key does not change.
    private static func stampIfMissing(_ attrs: [String: Any]) -> [String: Any] {
        let stamped = (attrs[kSecAttrGeneric as String] as? Data).flatMap { PinTime.decode($0) }
        guard stamped == nil, let modified = attrs[kSecAttrModificationDate as String] as? Date else { return [:] }
        return [kSecAttrGeneric as String: PinTime.encode(modified)]
    }

    private func rawPinnedKey(account: String) -> Data? {
        if case .found(let key) = rawRead(account: account) { return key }
        return nil
    }

    /// Moves every pin still on the old class to the class a fresh pin gets (attribute-only update, read back, nothing deleted),
    /// for the pins that no read has touched yet. Runs only while the Keychain is readable, one pass at a time, and no more once a
    /// pass finished with nothing failed; a failed or locked pass is tried again at the next unlock or launch.
    /// - Returns: the number of pins moved by this call.
    @discardableResult
    public func upgradeLegacyAccessibility(protectedData: ProtectedDataFlag = .shared) -> Int {
        #if canImport(Security)
        guard protectedData.isAvailable, Self.legacyClassPass.begin() else { return 0 }
        var finished = false
        defer { Self.legacyClassPass.end(finished: finished) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var items: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound {
            finished = protectedData.isAvailable
            if finished { PeerPinMigrationFlag.markDone() }
            return 0
        }
        guard status == errSecSuccess, let results = items as? [[String: Any]] else { return 0 }
        var moved = 0, left = 0, failed = 0
        for attrs in results {
            guard let account = attrs[kSecAttrAccount as String] as? String else { continue }
            switch KeychainAccessibilityMigration.upgradeIfNeeded(
                attributes: attrs,
                baseQuery: [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: Self.keychainService,
                    kSecAttrAccount as String: account
                ],
                category: .peerIdentityPin, tag: "PeerIdentityPinStore", extraAttributes: Self.stampIfMissing(attrs)) {
            case .unchanged: break
            case .upgraded: moved += 1
            case .leftForUser: left += 1
            case .failed: failed += 1
            }
        }
        if moved + left + failed > 0 {
            print("[PeerIdentityPinStore] class pass moved=\(moved) left=\(left) failed=\(failed) of=\(results.count)")
        }
        finished = failed == 0 && left == 0 && protectedData.isAvailable
        // Set only when nothing is left on the old class and nothing failed (see `PeerPinMigrationFlag`).
        if finished {
            PeerPinMigrationFlag.markDone()
            print("[PeerIdentityPinStore] migration done moved=\(moved)")
        }
        return moved
        #else
        return 0
        #endif
    }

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

    // MARK: - Pin-or-match (TOFU)

    /// Trust-On-First-Use pin/compare for `(contactId, deviceId)`'s long-term
    /// Ed25519 key.
    ///
    /// - No existing pin → store `ed25519Pub` and return `.pinnedNew`.
    /// - Existing pin equals `ed25519Pub` → return `.match` (no write).
    /// - Existing pin DIFFERS → return `.mismatch` and DO NOT overwrite — the
    ///   immutable-on-mismatch property is what makes a key-swap detectable.
    ///
    /// D11: the pin is write-once-immutable per-(peer, device). A SECOND device
    /// for the same peer resolves to a different account → no existing pin →
    /// `.pinnedNew` (not `.mismatch`). When `deviceId` is nil/empty the legacy
    /// bare-`contactId` account is used (migration anchor / graceful fallback).
    ///
    /// Returns `.mismatch` for a malformed argument (empty / not 32 bytes, or a
    /// small-order / non-canonical Ed25519 key: `Ed25519IdentityKeyPolicy`) so
    /// the caller fails closed rather than pinning garbage. The `@discardableResult`
    /// lets call sites that only care about the side-effect (first-contact pin
    /// after a successful verify) ignore the return.
    @discardableResult
    public func pinOrMatch(contactId: String, ed25519Pub: Data, deviceId: String? = nil) -> PinResult {
        guard !contactId.isEmpty, Ed25519IdentityKeyPolicy.isAcceptable(ed25519Pub) else { return .mismatch }

        let account = Self.account(contactId, deviceId)

        // Migration anchor: if there is NO per-device pin yet but a LEGACY bare
        // pin exists for this peer, treat the legacy pin as THIS (first/legacy)
        // device's pin so a concrete device id does not orphan it into a silent
        // re-TOFU. Compare against the legacy pin; on a match it stays put (it is
        // already the immutable first-device pin), on a difference it is the
        // mismatch alarm — exactly the pre-D11 semantics for the first device.
        if let d = deviceId, !d.isEmpty,
           rawPinnedKey(account: account) == nil,
           let legacy = rawPinnedKey(account: contactId) {
            return legacy == ed25519Pub ? .match : .mismatch
        }

        if let existing = rawPinnedKey(account: account) {
            // Constant-time-ish compare is unnecessary here (the pinned key is
            // not secret — it is a public identity key), but `Data ==` is a
            // single length-checked memcmp which is fine.
            return existing == ed25519Pub ? .match : .mismatch
        }

        #if canImport(Security)
        // A device added to a peer that already has a pin is a change of what is known about the peer.
        let peerHadAnotherPin: Bool = !allPinnedKeys(contactId: contactId).isEmpty
        let status = addPin(account: account, key: ed25519Pub)
        if status == errSecDuplicateItem {
            // Raced with another writer between the read above and this add.
            // Re-read and compare so two concurrent first-contacts converge on
            // ONE pin (and a racing different key is reported as a mismatch
            // rather than silently overwriting).
            if let now = rawPinnedKey(account: account) {
                return now == ed25519Pub ? .match : .mismatch
            }
            return .mismatch
        }
        guard status == errSecSuccess else {
            // A failed write (e.g. device locked / interaction-not-allowed)
            // must NOT be reported as a successful pin. Treat as mismatch so the
            // caller fails closed; the pin can be retried on a later handshake.
            return .mismatch
        }
        if peerHadAnotherPin { Self.announceChange(contactId: contactId) }
        return .pinnedNew
        #else
        return .mismatch
        #endif
    }

    // MARK: - Set-proven re-pin (D11 rotation)

    /// W-SASPIN (2026-09-08) — overwrite the pin for `(contactId, deviceId)` with a
    /// key the policy has ALREADY proven: `.authenticatedRepinFromPublished`, i.e.
    /// the bundle key is ∈ the server-published per-device set AND its own
    /// signature verified. `pinOrMatch` above is deliberately write-once, so the
    /// D11 "silent additive re-pin" the actuator wired to it was a no-op whenever a
    /// pin already existed: after a legitimate rotation (reinstall / number
    /// recovery) the stale pin stayed forever, and every reader that derives the
    /// identity tag from the pin (`SasVerificationStore`, `PeerTrustEvaluator`)
    /// disagreed with the key the handshake had actually verified.
    ///
    /// NEVER call this with an unverified key — the actuator reaches it only from
    /// the set-proven verdict; a plain `.authenticated` verdict still goes through
    /// the write-once `pinOrMatch`. NEVER call it without first checking whether
    /// the account being written already carries a human-verified SAS binding —
    /// this method has no knowledge of `SasVerificationStore` (a Persistence-layer
    /// type cannot depend on it) and will overwrite unconditionally; the caller
    /// (`AppState.commitSetProvenRepinForDevice`) is where that refusal lives
    /// (W-VERIFIEDNOREPIN, adversarial review 2026-09-08 — mirrors Android's
    /// `EnsurePeerTrustPinnedUseCase`: a server-proven rotation may silently
    /// re-pin a TOFU-only peer, never one the user has explicitly verified).
    public enum RepinOutcome {
        /// No pin existed at this EXACT (contactId, deviceId) account (a legacy
        /// bare pin for the SAME peer may still exist untouched — this is
        /// additive, a new device, not a destructive change to it).
        case added
        /// A pin existed at this exact account and DIFFERED — it was replaced.
        /// This is the only outcome that may invalidate a SAS record.
        case overwritten
        /// A pin existed and already equalled the argument key — no write.
        case unchanged
        /// The Keychain write failed; the previous pin, if any, is untouched.
        case failed
    }

    @discardableResult
    public func repin(contactId: String, ed25519Pub: Data, deviceId: String? = nil) -> RepinOutcome {
        // A small-order / non-canonical key is never written (`Ed25519IdentityKeyPolicy`): same outcome
        // as a failed write, the previous pin stays.
        guard !contactId.isEmpty, Ed25519IdentityKeyPolicy.isAcceptable(ed25519Pub) else { return .failed }
        let account = Self.account(contactId, deviceId)
        let existing = rawPinnedKey(account: account)
        if existing == ed25519Pub { return .unchanged }
        #if canImport(Security)
        if existing != nil {
            let replaced: Bool = updatePin(account: account, key: ed25519Pub)
            if replaced { Self.announceChange(contactId: contactId) }
            return replaced ? .overwritten : .failed
        }
        let peerHadAnotherPin: Bool = !allPinnedKeys(contactId: contactId).isEmpty
        let added: Bool = addPin(account: account, key: ed25519Pub) == errSecSuccess
        if added && peerHadAnotherPin { Self.announceChange(contactId: contactId) }
        return added ? .added : .failed
        #else
        return .failed
        #endif
    }

    /// Writes the pin of EXACTLY `(contactId, deviceId)` when there is none yet, for a key that a call has just authenticated for
    /// that device. Never replaces a pin, never reads or writes the legacy bare-`contactId` item. True when the pin now holds `key`.
    @discardableResult
    public func pinExactIfAbsent(contactId: String, deviceId: String, ed25519Pub: Data) -> Bool {
        #if canImport(Security)
        guard !contactId.isEmpty, !deviceId.isEmpty, Ed25519IdentityKeyPolicy.isAcceptable(ed25519Pub) else { return false }
        let account = Self.account(contactId, deviceId)
        if let existing = rawPinnedKey(account: account) { return existing == ed25519Pub }
        return addPin(account: account, key: ed25519Pub) == errSecSuccess
        #else
        return false
        #endif
    }

    // MARK: - Pinned-at time

    // The only two places that write a pin to the Keychain. Both stamp the pinned-at time into `kSecAttrGeneric`, so no path that
    // adds or replaces a key can leave the age of the key behind (a source scan test fails on any other write to this service).
    // A write that does not change the key (`pinOrMatch` on a match, `repin` with the same key) never reaches them, so the age of
    // a key is not reset by being seen again.
    #if canImport(Security)
    private func addPin(account: String, key: Data) -> OSStatus {
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: key,
            kSecAttrGeneric as String: PinTime.encode(clock()),
            kSecAttrAccessible as String: KeychainAccessibilityPolicy.secAttrAccessible(for: .peerIdentityPin)
        ]
        return SecItemAdd(add as CFDictionary, nil)
    }

    private func updatePin(account: String, key: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account
        ]
        let update: [String: Any] = [
            kSecValueData as String: key,
            kSecAttrGeneric as String: PinTime.encode(clock())
        ]
        return SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecSuccess
    }
    #endif

    /// The key pinned at EXACTLY `(contactId, deviceId)`: no fallback to the legacy bare-`contactId` item. nil with no device id.
    public func exactPinnedKey(contactId: String, deviceId: String?) -> Data? {
        guard !contactId.isEmpty, let d = deviceId, !d.isEmpty else { return nil }
        return rawPinnedKey(account: Self.account(contactId, d))
    }

    /// When the key pinned at EXACTLY `(contactId, deviceId)` was pinned: the time written with it, or, for an item written before
    /// the time existed, the Keychain modification date of the item (never earlier than the real pin, so the age of the key is never
    /// overstated). No fallback to the legacy bare-`contactId` item and none to any other time. nil when there is no such pin, no
    /// device id, or nothing readable.
    public func pinnedAt(contactId: String, deviceId: String?) -> Date? {
        #if canImport(Security)
        guard !contactId.isEmpty, let d = deviceId, !d.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.account(contactId, d),
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let attrs = item as? [String: Any] else { return nil }
        return PinTime.resolve(
            stamped: attrs[kSecAttrGeneric as String] as? Data, modified: attrs[kSecAttrModificationDate as String] as? Date)
        #else
        return nil
        #endif
    }

    // MARK: - Wipe

    /// Forget the pin(s) for a single peer — used when the user explicitly resets
    /// a contact (the next handshake re-TOFU-pins).
    ///
    /// - `deviceId == nil` → wipe BOTH the legacy bare-`contactId` pin AND every
    ///   per-device pin for the peer (full per-peer reset).
    /// - `deviceId` non-empty → wipe only that one device's pin.
    public func wipe(contactId: String, deviceId: String? = nil) {
        #if canImport(Security)
        guard !contactId.isEmpty else { return }
        if let d = deviceId, !d.isEmpty {
            deleteAccount(Self.account(contactId, d))
            return
        }
        // Full per-peer reset: the legacy bare account + all "<contactId>|<dev>"
        // composite accounts. Keychain has no prefix-delete, so enumerate this
        // service's accounts and delete the ones that belong to this peer.
        deleteAccount(contactId)
        let prefix = contactId + "|"
        for acct in allAccounts() where acct.hasPrefix(prefix) {
            deleteAccount(acct)
        }
        #endif
    }

    /// Forget ONLY the legacy bare-`contactId` pin, leaving every real
    /// per-(peer,device) pin untouched.
    ///
    /// Used by the PASSIVE contact-screen "accept new identity" flow
    /// (`PeerTrustEvaluator.acceptNewFingerprint`), which only ever
    /// evaluates the legacy bare account (it has no device-id context).
    /// `wipe(contactId:deviceId: nil)` is a full per-peer reset and would
    /// ALSO discard per-device pins established by real, cryptographically
    /// verified call handshakes (`AppState.commitTofuPinForDevice`) — pins
    /// the passive screen never showed as changed and the user never
    /// consented to reset. Confirmed: accepting
    /// a rotation the user was warned about for "this identity" must not
    /// have a blast radius of "every device pin this peer ever had."
    public func wipeLegacyOnly(contactId: String) {
        #if canImport(Security)
        guard !contactId.isEmpty else { return }
        deleteAccount(contactId)
        #endif
    }

    /// Delete one Keychain account in this service. No-op if absent.
    private func deleteAccount(_ account: String) {
        #if canImport(Security)
        guard !account.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        #endif
    }

    /// Enumerate every `kSecAttrAccount` stored under this service. Used only by
    /// the full per-peer `wipe` to find composite accounts to delete.
    private func allAccounts() -> [String] {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var items: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        guard status == errSecSuccess, let arr = items as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { $0[kSecAttrAccount as String] as? String }
        #else
        return []
        #endif
    }

    /// Forget every peer pin (account wipe / logout).
    public func wipeAll() {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService
        ]
        SecItemDelete(query as CFDictionary)
        #endif
    }
}

/// The pinned-at time of a key as it is stored: 8 bytes, big-endian unix seconds, in `kSecAttrGeneric`. Rounded up to the
/// second, so the age of a key is never overstated.
enum PinTime {
    static func encode(_ date: Date) -> Data {
        let seconds = UInt64(max(0, min(date.timeIntervalSince1970.rounded(.up), Double(Int32.max) * 4)))
        return Data((0..<8).map { UInt8(truncatingIfNeeded: seconds >> UInt64(56 - 8 * $0)) })
    }

    /// The stored time, or nil when the data is not exactly 8 bytes (or is not a plausible time).
    static func decode(_ data: Data) -> Date? {
        guard data.count == 8 else { return nil }
        var seconds: UInt64 = 0
        for b in data { seconds = (seconds << 8) | UInt64(b) }
        guard seconds <= UInt64(Int32.max) * 4 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    /// The stamped time when there is a valid one, otherwise the modification date of the item (an item written before the stamp).
    static func resolve(stamped: Data?, modified: Date?) -> Date? {
        if let stamped, let date = decode(stamped) { return date }
        return modified
    }
}
