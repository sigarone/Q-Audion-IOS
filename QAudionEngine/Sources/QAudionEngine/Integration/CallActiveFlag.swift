import Foundation

/// Whether a call is up right now, for the background work of the process that slows down during one. The app sets
/// it at every change of the call state. Thread safe.
public final class CallActiveFlag: @unchecked Sendable {
    public static let shared = CallActiveFlag()

    private let lock = NSLock()
    private var active = false

    public init() {}

    public var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }

    public func set(_ value: Bool) {
        lock.lock()
        active = value
        lock.unlock()
    }
}

/// How often the diagnostic uploads of the process leave the phone.
///
/// Outside a call nothing changes: every periodic pass may upload. During a call a periodic pass uploads only when
/// the period of that kind of upload has passed since the last one, so the radio and the CPU are left to the call;
/// a pass with something urgent (a warning or an error is waiting, or an upload has to be repeated) uploads at once.
/// Nothing is dropped by this rule: what is not sent at one pass is sent at a later one.
public enum CallUploadCadence {
    /// Seconds between two uploads of log lines during a call.
    public static let liveLogInCallSeconds: Double = 10
    /// Seconds between two uploads of telemetry events during a call.
    public static let telemetryInCallSeconds: Double = 15

    public static func uploadDue(inCall: Bool, urgent: Bool, secondsSinceLast: Double, inCallSeconds: Double) -> Bool {
        if !inCall || urgent { return true }
        // A clock that went back is not a reason to hold an upload.
        return secondsSinceLast < 0 || secondsSinceLast >= inCallSeconds
    }
}
