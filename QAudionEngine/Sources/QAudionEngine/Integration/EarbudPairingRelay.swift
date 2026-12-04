import CryptoKit
import Foundation

/// CL-5.9 — iOS mirror of Android EarbudPairingRelay.kt.
///
/// Orchestrates the 3-message GATT pairing exchange (PAIR_BEGIN → PAIR_RESP → PAIR_FIN)
/// via an EarbudPairingGattProxy.
///
/// ## Parameter semantics (identical to Android Kotlin relay)
///
///   ownPkSe / ownMaterial / ownEid   = the OTHER earbud's data (relayed from the other phone).
///                                       Sent in PAIR_BEGIN; firmware sees it as peer_pk_se ||
///                                       peer_mat || peer_eid.
///   peerPkSe / peerMaterial / peerEid = the CONNECTED earbud's data (currently unused in body;
///                                        kept for documentation and future use).
///
/// ## Two-call pairing sequence (full pair)
///
///   Call 1 — connect to RESPONDER (larger eid), pass INITIATOR's pk_pq as ownMaterial.
///             RESPONDER generates ct_ee; both earbuds receive pair_id + confirm.
///   Call 2 — connect to INITIATOR (smaller eid), pass RESPONDER's ct_ee as ownMaterial.
///             INITIATOR decapsulates; both earbuds seal ss_ee to NVS after PAIR_FIN.
///
/// ## Timeouts
///   PAIR_BEGIN write + PAIR_RESP read : 60 s
public final class EarbudPairingRelay {

    // MARK: - Result

    public enum PairResult {
        /// Pairing complete. `pairId` is the canonical 32-byte pair identifier.
        /// `ctEe` is non-nil when the connected earbud acted as RESPONDER —
        /// caller should publish it so the INITIATOR phone can complete Stage-2.
        case success(pairId: Data, ctEe: Data? = nil)
        /// Transient failure — retry after reconnection or fresh attestation.
        case `defer`(reason: String, pairRespCached: Bool = false)
        case sasRejected(pairId: Data)

        public var needsFreshLink: Bool {
            switch self {
            case .success:
                return false
            case .defer(_, let pairRespCached):
                return pairRespCached
            case .sasRejected:
                return true
            }
        }
    }

    // MARK: - Private constants

    private static let pairingTimeoutNS: UInt64 = 60 * 1_000_000_000

    /// How long the person has to compare the words and answer before the pairing is aborted.
    public static let sasConfirmTimeoutDefault: TimeInterval = 120

    public static let finTimeoutDefault: TimeInterval = 10

    // MARK: - Init

    private let gatt: EarbudPairingGattProxy
    private let sasConfirmTimeoutNS: UInt64
    private let finTimeoutNS: UInt64

    public init(gatt: EarbudPairingGattProxy,
                sasConfirmTimeout: TimeInterval = EarbudPairingRelay.sasConfirmTimeoutDefault,
                finTimeout: TimeInterval = EarbudPairingRelay.finTimeoutDefault) {
        self.gatt = gatt
        self.sasConfirmTimeoutNS = UInt64(max(0, sasConfirmTimeout) * 1_000_000_000)
        self.finTimeoutNS = UInt64(max(0, finTimeout) * 1_000_000_000)
    }

    // MARK: - Public API

    /// Execute one full pairing exchange against the currently-connected earbud.
    ///
    /// - Parameters:
    ///   - peerPkSe:    Connected earbud's SE pk (32 B) from attestation  (unused in body)
    ///   - peerMaterial: Connected earbud's material (1568 B)              (unused in body)
    ///   - peerEid:     Connected earbud's eid SHA-256(pkSe) (32 B)       (unused in body)
    ///   - ownPkSe:    OTHER earbud's SE pk (32 B) relayed by other phone
    ///   - ownMaterial: OTHER earbud's material (1568 B): pk_pq on first call; ct_ee on second
    ///   - ownEid:     SHA-256(ownPkSe) (32 B)
    public func pairWithPeer(
        peerPkSe: Data, peerMaterial: Data, peerEid: Data,
        ownPkSe: Data, ownMaterial: Data, ownEid: Data,
        isConfirmed: @escaping @Sendable (Data) async -> Bool
    ) async -> PairResult {
        guard gatt.isConnected else { return .defer(reason: "earbud_not_connected") }

        // PAIR_BEGIN payload = ownPkSe || ownMaterial || ownEid (other earbud's data)
        let beginPayload = EarbudPairGatt.buildPairBegin(
            ownPkSe: ownPkSe, ownMaterial: ownMaterial, ownEid: ownEid)

        // c5: write PAIR_BEGIN (1632 B fragmented)
        do {
            try await withThrowingTimeout(nanoseconds: Self.pairingTimeoutNS) { [gatt] in
                try await gatt.writePairBegin(beginPayload)
            }
        } catch {
            return .defer(reason: "pair_begin_failed:\(error)")
        }

        let pairRespData: Data
        do {
            pairRespData = try await withThrowingTimeout(nanoseconds: Self.pairingTimeoutNS) { [gatt] in
                try await gatt.readPairResp()
            }
        } catch {
            return .defer(reason: "pair_resp_error:\(error)", pairRespCached: true)
        }

        guard let resp = EarbudPairGatt.parsePairResp(pairRespData) else {
            return .defer(reason: "pair_resp_parse_failed", pairRespCached: true)
        }

        // Role: INITIATOR = lex-lesser eid (unsigned byte comparison, Swift UInt8)
        let selfIsInitiator = EarbudPairTranscript.isInitiator(selfEid: ownEid, peerEid: resp.eid)
        let eidI = selfIsInitiator ? ownEid  : resp.eid
        let eidR = selfIsInitiator ? resp.eid : ownEid

        let computedPairId = EarbudPairTranscript.pairId(eidA: ownEid, eidB: resp.eid)

        // ct_ee is always in the RESPONDER's material field
        let ctEe = selfIsInitiator ? resp.material : ownMaterial

        let sha256CtEe = Data(SHA256.hash(data: ctEe))
        let confirm = EarbudPairGatt.buildPairFin(
            pairId: computedPairId, eidI: eidI, eidR: eidR, sha256CtEe: sha256CtEe)

        let confirmed = await waitForConfirmation(pairId: computedPairId, isConfirmed: isConfirmed)
        guard confirmed else {
            return .sasRejected(pairId: computedPairId)
        }

        do {
            try await withCancellationAtDeadline(nanoseconds: finTimeoutNS) { [gatt] in
                try await gatt.writePairFin(confirm)
            }
        } catch {
            return .defer(reason: "pair_fin_failed:\(error)", pairRespCached: true)
        }

        // Pass ctEe only when connected earbud was RESPONDER (selfIsInitiator=true →
        // ctEe came from resp.material, i.e. earbud generated ct_ee).
        let ctEeOut: Data? = selfIsInitiator ? ctEe : nil
        return .success(pairId: computedPairId, ctEe: ctEeOut)
    }

    // MARK: - SAS gate

    private func waitForConfirmation(
        pairId: Data,
        isConfirmed: @escaping @Sendable (Data) async -> Bool
    ) async -> Bool {
        let timeoutNS = sasConfirmTimeoutNS
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await isConfirmed(pairId) }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: timeoutNS)
                } catch {
                    return false   // cancelled because the answer came first: ignored
                }
                return false       // timed out: not confirmed
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

// MARK: - Timeout helpers

private enum DeadlineOutcome<T: Sendable>: Sendable {
    case finished(T)
    case deadline
}

private func withCancellationAtDeadline<T: Sendable>(
    nanoseconds: UInt64,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: DeadlineOutcome<T>.self) { group in
        group.addTask {
            let value = try await operation()
            return .finished(value)
        }
        group.addTask {
            // A cancelled sleep (the operation finished first, or the caller was cancelled) ends this child too.
            try? await Task.sleep(nanoseconds: nanoseconds)
            return .deadline
        }
        while let outcome = try await group.next() {
            switch outcome {
            case .finished(let value):
                group.cancelAll()
                return value
            case .deadline:
                group.cancelAll()   // withdraws the operation if it still waits; one that has started goes on
            }
        }
        throw CancellationError()
    }
}

private func withThrowingTimeout<T: Sendable>(
    nanoseconds: UInt64,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: nanoseconds)
            throw CancellationError()
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
    }
}
