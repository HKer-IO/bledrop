import Foundation

// The few waiting tools the session needs, all on the main actor. Every task the session starts
// inherits the main actor, so its state has one owner and needs no locks, and a test can step
// it with a fake clock. Each tool here stands in for a kotlinx.coroutines one the Android
// session uses: Pending for a CompletableDeferred or a select, Taps for a rendezvous Channel,
// Observed for a StateFlow, Children for the jobs a coroutineScope waits for.

/// Time as the session sees it. Every wait on time goes through one, so a test drives the
/// session with a virtual clock.
@MainActor
public protocol ShareClock: AnyObject {
    /// Suspends for `seconds`; forever when it is infinite; not at all when it is zero or less.
    /// Throws `CancellationError` when the task is cancelled.
    func sleep(_ seconds: TimeInterval) async throws
}

/// The wall clock.
public final class SystemShareClock: ShareClock {
    public nonisolated init() {}

    public func sleep(_ seconds: TimeInterval) async throws {
        if seconds <= 0 { return }
        guard seconds.isFinite else {
            try await Pending<Void>().value()
            return
        }
        // Capped so the nanoseconds fit; a wait of years is a wait for cancellation anyway.
        try await Task.sleep(nanoseconds: UInt64(min(seconds, 1e9) * 1e9))
    }
}

/// A mutable value shared by the tasks of one session. Main actor only.
@MainActor
final class Box<T> {
    var value: T

    init(_ value: T) {
        self.value = value
    }
}

/// One outcome, set once by whichever source comes first: a tap, a timer, a change. The first
/// `finish` wins and runs the cleanups, which take the other sources off their lists at once,
/// so a later tap finds nobody waiting here.
@MainActor
final class Pending<T> {
    private var continuation: CheckedContinuation<T, Error>?
    private var outcome: Result<T, Error>?
    private var cleanups: [() -> Void] = []

    nonisolated init() {}

    var isDone: Bool { outcome != nil }

    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        guard outcome == nil else { return false }
        outcome = result
        let run = cleanups
        cleanups = []
        run.forEach { $0() }
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
        }
        return true
    }

    /// Runs `cleanup` when this is finished, or now if it is.
    func onDone(_ cleanup: @escaping () -> Void) {
        if outcome != nil { cleanup() } else { cleanups.append(cleanup) }
    }

    /// Finishes with `value` after `seconds` on `clock`, unless something else finishes first.
    func finish(after seconds: TimeInterval, with value: T, on clock: ShareClock) {
        let timer = Task { @MainActor [weak self] in
            do { try await clock.sleep(seconds) } catch { return }
            self?.finish(.success(value))
        }
        onDone { timer.cancel() }
    }

    /// Waits for the outcome. Only one task may wait. Cancelling it finishes with `CancellationError`.
    func value() async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                if let outcome {
                    continuation.resume(with: outcome)
                } else {
                    self.continuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }
}

/// A rendezvous: a tap reaches only a phase that is waiting for it right now. A stale or double
/// tap finds nobody and is dropped.
@MainActor
final class Taps {
    private var waiting: [(id: Int, take: () -> Bool)] = []
    private var nextId = 0

    nonisolated init() {}

    /// Hands the tap to the first phase waiting, or drops it.
    func offer() {
        while !waiting.isEmpty {
            if waiting.removeFirst().take() { return }
        }
    }

    /// A tap from now until `pending` is finished finishes it with `value`.
    func register<T>(_ pending: Pending<T>, as value: T) {
        let id = nextId
        nextId += 1
        waiting.append((id, { pending.finish(.success(value)) }))
        pending.onDone { [weak self] in self?.waiting.removeAll { $0.id == id } }
    }

    func receive() async throws {
        let pending = Pending<Void>()
        register(pending, as: ())
        try await pending.value()
    }
}

/// Codes the user types, or nil for Cancel, handed to the one phase waiting for one.
@MainActor
final class Codes {
    private var waiting: Pending<String?>?
    private var closed = false

    nonisolated init() {}

    func offer(_ code: String?) {
        guard let pending = waiting else { return }
        waiting = nil
        _ = pending.finish(.success(code))
    }

    /// The share is over: a code waited for now or later is nil. The wait runs in a task the
    /// pairing thread made, which cancelling the lap does not reach, so this is what ends it.
    func close() {
        closed = true
        offer(nil)
    }

    func receive() async throws -> String? {
        if closed { return nil }
        let pending = Pending<String?>()
        waiting = pending
        return try await pending.value()
    }
}

/// A value whose watchers see every change, at once.
@MainActor
final class Observed<T> {
    private var watchers: [(id: Int, see: (T) -> Void)] = []
    private var nextId = 0

    private var current: T

    var value: T {
        get { current }
        set {
            current = newValue
            for watcher in watchers { watcher.see(newValue) }
        }
    }

    init(_ value: T) {
        current = value
    }

    func watch(_ see: @escaping (T) -> Void) -> Int {
        let id = nextId
        nextId += 1
        watchers.append((id, see))
        return id
    }

    func unwatch(_ id: Int) {
        watchers.removeAll { $0.id == id }
    }

    /// Finishes `pending` with `outcome` as soon as `test` holds, which may be now.
    func finish<R>(_ pending: Pending<R>, with outcome: R, when test: @escaping (T) -> Bool) {
        if test(value) {
            pending.finish(.success(outcome))
            return
        }
        let id = watch { if test($0) { pending.finish(.success(outcome)) } }
        pending.onDone { [weak self] in self?.unwatch(id) }
    }

    /// The first value, the present one included, for which `test` holds.
    func first(where test: @escaping (T) -> Bool) async throws -> T {
        if test(value) { return value }
        let pending = Pending<T>()
        let id = watch { if test($0) { pending.finish(.success($0)) } }
        pending.onDone { [weak self] in self?.unwatch(id) }
        return try await pending.value()
    }
}

/// Tasks a scope starts and waits for, and cancels when it is cancelled.
@MainActor
final class Children {
    private var tasks: [Task<Void, Never>] = []
    private var cancelled = false

    nonisolated init() {}

    func add(_ work: @escaping @MainActor () async -> Void) {
        let task = Task { @MainActor in await work() }
        if cancelled { task.cancel() }
        tasks.append(task)
    }

    func cancelAll() {
        cancelled = true
        tasks.forEach { $0.cancel() }
    }

    /// Waits for every task, those added meanwhile too.
    func join() async {
        var i = 0
        while i < tasks.count {
            await tasks[i].value
            i += 1
        }
    }
}

/// Runs `work` for at most `seconds`, then cancels it. Nil: the time ran out, and `work` has
/// unwound. Like Kotlin's `withTimeoutOrNull` it waits for the cancelled work to end, and a
/// cancelled caller gets `CancellationError` once it has.
@MainActor
func withTimeoutOrNil<T>(
    _ seconds: TimeInterval,
    on clock: ShareClock,
    _ work: @escaping @MainActor () async throws -> T
) async throws -> T? {
    let out = Box<Result<T, Error>?>(nil)
    let task = Task { @MainActor in
        do { out.value = .success(try await work()) } catch { out.value = .failure(error) }
    }
    let timedOut = Box(false)
    let timer = Task { @MainActor in
        do { try await clock.sleep(seconds) } catch { return }
        timedOut.value = true
        task.cancel()
    }
    await withTaskCancellationHandler {
        await task.value
    } onCancel: {
        task.cancel()
    }
    timer.cancel()
    if Task.isCancelled { throw CancellationError() }
    // Work that finished as the timer fired still finished: a write that went out is sent.
    if case .success(let value)? = out.value { return value }
    if timedOut.value { return nil }
    return try out.value!.get()
}
