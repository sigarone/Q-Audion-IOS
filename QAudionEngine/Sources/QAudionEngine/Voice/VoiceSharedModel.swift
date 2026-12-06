import Foundation

/// One loaded model for the whole process, shared by every component that runs it.
///
/// A user takes a lease for as long as it may run the model (`retain` / `release`). The model itself is loaded by
/// the first `get` of any user, not by the lease, so a user that never runs the model never loads it. When the
/// last lease is released the model is closed and forgotten; the next `get` loads it again. A load that failed is
/// not retried while a lease is held (the failure is the answer for that period), and is forgotten with the last
/// release.
///
/// `get` holds the lock for the whole load, so a second user that needs the model at the same time waits for that
/// one load instead of starting another. The run itself is outside this type: the caller keeps the returned
/// object for the duration of its run, so a release on another thread never closes a model that is running.
final class SharedModel<Model: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private let close: (Model) -> Void
    private var model: Model?
    private var failed = false
    private var leases = 0
    private var loadCount = 0
    private var laterCloseTicket: UInt64 = 0

    init(close: @escaping (Model) -> Void = { _ in }) {
        self.close = close
    }

    /// Loads since creation (a diagnostic, and what the tests read).
    var loads: Int { lock.lock(); defer { lock.unlock() }; return loadCount }
    var isLoaded: Bool { lock.lock(); defer { lock.unlock() }; return model != nil }
    var leaseCount: Int { lock.lock(); defer { lock.unlock() }; return leases }

    func retain() {
        lock.lock()
        leases += 1
        lock.unlock()
    }

    /// Gives a lease back. The last one closes the model.
    func release() {
        lock.lock()
        leases = max(0, leases - 1)
        let closing = leases == 0 ? takeLocked() : nil
        lock.unlock()
        if let closing { close(closing) }
    }

    /// Closes the model if no lease is held (a model loaded by a user that took no lease).
    func closeIfUnused() {
        lock.lock()
        let closing = leases == 0 ? takeLocked() : nil
        lock.unlock()
        if let closing { close(closing) }
    }

    /// Closes the model `seconds` from now if no lease is held then. For a user that runs the model without a lease
    /// (work that arrives after its call gave the lease back): the model does not stay loaded with nobody holding
    /// it, and a burst of such runs does not load it once per run, since each call replaces the one before.
    func closeIfUnusedLater(after seconds: Double, on queue: DispatchQueue = .global(qos: .utility)) {
        lock.lock()
        laterCloseTicket &+= 1
        let ticket = laterCloseTicket
        lock.unlock()
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.laterCloseTicket == ticket
            self.lock.unlock()
            if current { self.closeIfUnused() }
        }
    }

    private func takeLocked() -> Model? {
        let current = model
        model = nil
        failed = false
        return current
    }

    /// The model, loaded with `load` if it is not in memory. Nil when the load fails (now, or earlier in this
    /// lease period).
    func get(_ load: () throws -> Model) -> Model? {
        lock.lock()
        defer { lock.unlock() }
        if let model { return model }
        if failed { return nil }
        do {
            let fresh = try load()
            loadCount += 1
            model = fresh
            return fresh
        } catch {
            failed = true
            return nil
        }
    }
}
