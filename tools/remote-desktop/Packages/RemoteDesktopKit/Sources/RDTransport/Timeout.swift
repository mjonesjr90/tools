import Synchronization

/// Runs `operation`, giving up with `TransportError.timedOut` after `duration`.
///
/// On timeout the operation's task is cancelled but **not awaited**, so this returns on time even
/// if the operation ignores cancellation. That matters for network calls whose cancellation
/// behaviour we don't control.
public func withTimeout<T: Sendable>(
    _ duration: Duration, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = TimeoutRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.start(continuation: continuation, duration: duration, operation: operation)
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

private final class TimeoutRace<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, any Error>?
        var operation: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var finished = false
    }

    private let state = Mutex(State())

    func start(
        continuation: CheckedContinuation<T, any Error>, duration: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) {
        let alreadyFinished = state.withLock { state in
            if state.finished { return true }
            state.continuation = continuation
            return false
        }
        if alreadyFinished {
            // Cancelled before we got going.
            continuation.resume(throwing: CancellationError())
            return
        }
        let operationTask = Task {
            do {
                self.finish(.success(try await operation()))
            } catch {
                self.finish(.failure(error))
            }
        }
        let timerTask = Task {
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            self.finish(.failure(TransportError.timedOut))
        }
        let late = state.withLock { state in
            state.operation = operationTask
            state.timer = timerTask
            return state.finished
        }
        if late {
            operationTask.cancel()
            timerTask.cancel()
        }
    }

    func finish(_ result: Result<T, any Error>) {
        let (continuation, operation, timer) = state.withLock { state in
            defer {
                state.finished = true
                state.continuation = nil
                state.operation = nil
                state.timer = nil
            }
            return (state.continuation, state.operation, state.timer)
        }
        operation?.cancel()
        timer?.cancel()
        continuation?.resume(with: result)
    }
}
