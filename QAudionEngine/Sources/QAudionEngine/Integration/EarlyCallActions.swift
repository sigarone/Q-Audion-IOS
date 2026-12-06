import Foundation

/// The rings the VoIP push delegate reported before the app state existed, and what happened to them since.
///
/// A 1:1 push that arrives with no owner is reported as a ringing call at once. Until the owner exists nothing of
/// the app knows that call, so the delegate keeps this ledger: which rings it reported, and which of them a later
/// cancel push for the same call id ended. Pure value type, used on the main thread.
public struct EarlyRingLedger: Equatable, Sendable {
    private var ringing: Set<UUID> = []
    private var cancelled: Set<UUID> = []

    public init() {}

    /// A ring was handed to the system with no owner.
    public mutating func ringReported(_ uuid: UUID) {
        ringing.insert(uuid)
    }

    /// A cancel push arrived with no owner. True when it is for a ring of this ledger that is still open: the
    /// caller then ends that ring. False for any other call id, and for a ring that was already cancelled.
    public mutating func cancelArrived(_ uuid: UUID) -> Bool {
        guard ringing.contains(uuid), !cancelled.contains(uuid) else { return false }
        cancelled.insert(uuid)
        return true
    }

    /// True for a ring that a cancel push ended before the owner existed.
    public func wasCancelled(_ uuid: UUID) -> Bool {
        cancelled.contains(uuid)
    }

    /// True for a ring this ledger still holds.
    public func holds(_ uuid: UUID) -> Bool {
        ringing.contains(uuid)
    }

    /// The owner has taken the ring over: the ledger forgets it.
    public mutating func settled(_ uuid: UUID) {
        ringing.remove(uuid)
        cancelled.remove(uuid)
    }
}

/// The answer and end actions of the system call screen that arrived before the app could act on them.
///
/// The app wires its handlers when its state is built. An action that arrives earlier (a ring reported by the
/// push delegate with no owner, answered or declined at once) is kept here, in arrival order, and handed back in
/// that order when the handlers exist. An action that waits longer than `maxWaitSeconds` is given up, so the
/// system is never left without an answer to it. Pure value type; `Action` is the system's action object.
public struct PendingCallActions<Action> {
    public enum Kind: Equatable, Sendable {
        case answer
        case end
    }

    public struct Entry {
        public let kind: Kind
        public let uuid: UUID
        public let action: Action
        public let queuedAt: Double
    }

    /// Seconds an action may wait for the handlers.
    public static var maxWaitSeconds: Double { 8 }

    private var entries: [Entry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    public mutating func enqueue(_ kind: Kind, uuid: UUID, action: Action, now: Double) {
        entries.append(Entry(kind: kind, uuid: uuid, action: action, queuedAt: now))
    }

    /// Every waiting action, oldest first; the queue is empty afterwards.
    public mutating func drain() -> [Entry] {
        let all = entries
        entries = []
        return all
    }

    /// The actions that have waited `maxWaitSeconds` or more at `now`, oldest first, removed from the queue.
    public mutating func takeExpired(now: Double) -> [Entry] {
        let expired = entries.filter { now - $0.queuedAt >= Self.maxWaitSeconds }
        entries.removeAll { now - $0.queuedAt >= Self.maxWaitSeconds }
        return expired
    }

    /// What is waiting for `uuid`, in arrival order.
    public func kinds(for uuid: UUID) -> [Kind] {
        entries.filter { $0.uuid == uuid }.map { $0.kind }
    }
}

/// Whether the VoIP push registry may be created at the very start of a launch, before the app state exists.
///
/// It must never be created while the app runs without the system call screen. That setting lives in storage the
/// system keeps unreadable until the first unlock after a restart, so a launch before that unlock cannot read it
/// there; a copy of the one value is kept in a file that is readable at any time. With neither the copy nor the
/// storage readable the answer is not known, and the registry is not created early: the app then registers when
/// its state is built, as it does without the early registry.
public enum EarlyRegistryGate {
    /// `copy`: the value of the always-readable copy, nil when there is none. `stored`: the value in the protected
    /// storage, nil when that storage cannot be read now.
    public static func mayInstall(copy: Bool?, stored: Bool?) -> Bool {
        if let callScreenOff = stored ?? copy { return !callScreenOff }
        return false
    }
}
