import Foundation

struct ScheduledOperation: Sendable {
    private let cancellation: @Sendable () -> Void

    init(cancellation: @escaping @Sendable () -> Void) {
        self.cancellation = cancellation
    }

    func cancel() {
        cancellation()
    }

    /// Cancellation that mutates main-queue state runs there even during off-main teardown.
    /// PendingOperation makes repeated cancellation deliver the cleanup at most once.
    static func mainQueueCancellation(_ cancellation: @escaping () -> Void) -> ScheduledOperation {
        let pending = PendingOperation(cancellation)
        return ScheduledOperation {
            if Thread.isMainThread { pending.perform() }
            else { DispatchQueue.main.async { pending.perform() } }
        }
    }

    static func mainQueue(
        after delay: TimeInterval,
        operation: @escaping () -> Void
    ) -> ScheduledOperation {
        scheduled(after: delay, enqueue: { delay, item in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }, operation: operation)
    }

    static func scheduled(after delay: TimeInterval,
                          enqueue: (TimeInterval, DispatchWorkItem) -> Void,
                          operation: @escaping () -> Void) -> ScheduledOperation {
        let pending = PendingOperation(operation)
        let item = DispatchWorkItem { pending.perform() }
        pending.attach(item)
        enqueue(delay, item)
        return ScheduledOperation {
            pending.cancel()
        }
    }
}

/// Clears both callback and work item on terminal paths so cancelled timers
/// do not wake their queue and captured objects are released immediately.
// Only the locked slots cross queues. Execution stays on the enqueueing
// scheduler's queue; cancelling clears the slot and cancels the work item.
private final class PendingOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var operation: (() -> Void)?
    private weak var workItem: DispatchWorkItem?

    init(_ operation: @escaping () -> Void) {
        self.operation = operation
    }

    func attach(_ item: DispatchWorkItem) {
        lock.lock()
        if operation != nil {
            workItem = item
        } else {
            lock.unlock()
            item.cancel()
            return
        }
        lock.unlock()
    }

    func perform() {
        lock.lock()
        let operation = self.operation
        self.operation = nil
        self.workItem = nil
        lock.unlock()
        operation?()
    }

    func cancel() {
        lock.lock()
        let cancelledOperation = operation
        let cancelledItem = workItem
        operation = nil
        workItem = nil
        lock.unlock()
        cancelledItem?.cancel()
        withExtendedLifetime(cancelledOperation) {}
    }
}

typealias OperationScheduler = (TimeInterval, @escaping () -> Void) -> ScheduledOperation
