import Foundation

public final class EarbudSerialGate: @unchecked Sendable {

    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var busy = false
    private var nextWaiterId: UInt64 = 0
    private var waiters: [Waiter] = []

    public init() {}

    public func run<T>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await body()
    }

    private func newWaiterId() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        nextWaiterId &+= 1
        return nextWaiterId
    }

    private func acquire() async throws {
        let id = newWaiterId()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                } else if busy {
                    waiters.append(Waiter(id: id, continuation: cont))
                    lock.unlock()
                } else {
                    busy = true
                    lock.unlock()
                    cont.resume()
                }
            }
        } onCancel: {
            lock.lock()
            let index = waiters.firstIndex { $0.id == id }
            let waiter = index.map { waiters.remove(at: $0) }
            lock.unlock()
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.continuation.resume()
        }
    }
}
