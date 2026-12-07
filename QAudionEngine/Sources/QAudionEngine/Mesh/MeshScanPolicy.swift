import Foundation

/// How the mesh scans for neighbours.
///
/// A scan that reports duplicates hands the app every advertisement of every neighbour, several a second each;
/// without them a neighbour is reported once, when it is first heard, and a new neighbour is reported either way.
/// The duplicates are only wanted while the app has nothing more important to do: during a call, and while the
/// device is under thermal pressure, the scan runs without them.
///
/// A scan without duplicates is started again every `refreshSeconds`, so a neighbour that the dial rules passed
/// over the first time (a backoff, a spacing between two dials) is heard again at that pace.
public enum MeshScanPolicy {
    public static let refreshSeconds: Double = 30

    public static func allowsDuplicates(callActive: Bool, thermalThinned: Bool) -> Bool {
        !(callActive || thermalThinned)
    }
}

/// When the periodic pass over the mesh outbox writes its line.
///
/// The pass runs every few seconds for as long as something waits. A line is written when the pass did something
/// (an attempt was repeated, an entry was given up) or when the number of waiting entries is not the one of the
/// last line; a pass that finds the same entries still waiting writes nothing. Pure value type.
public struct MeshOutboxLogGate: Equatable, Sendable {
    private var lastPending: Int?

    public init() {}

    public mutating func shouldLog(pending: Int, retried: Int, gaveUp: Int) -> Bool {
        let changed = pending != (lastPending ?? 0)
        guard retried > 0 || gaveUp > 0 || changed else { return false }
        lastPending = pending
        return true
    }
}
