import Synchronization
import TrikeClient

/// Runs `body`; if it has not finished within `limit`, it is cancelled and
/// `RequestTimedOut(method: what)` is thrown at once.
///
/// Not a task group: a group waits for every child before it returns, so a body that ignores
/// cancellation (a control request waits for its answer, not for cancellation) would hold the
/// caller past the deadline. Here the body keeps running in the background after the deadline;
/// its result is dropped.
func withDeadline<T: Sendable>(
    _ limit: Duration, _ what: String, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = DeadlineRace<T>()
    let work = Task { race.settle(await capturedResult(body)) }
    let timer = Task {
        try? await Task.sleep(for: limit)
        if !Task.isCancelled { race.settle(.failure(RequestTimedOut(method: what))) }
    }
    defer {
        timer.cancel()
        work.cancel()  // no-op once it has finished
    }
    return try await race.wait().get()
}

private func capturedResult<T: Sendable>(_ body: @Sendable () async throws -> T) async -> Result<T, any Error> {
    do { return .success(try await body()) } catch { return .failure(error) }
}

/// The first of the body's result and the deadline.
private final class DeadlineRace<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Result<T, any Error>, Never>?
        var result: Result<T, any Error>?
    }
    private let state = Mutex(State())

    func wait() async -> Result<T, any Error> {
        await withCheckedContinuation { continuation in
            let done = state.withLock { s -> Result<T, any Error>? in
                if let result = s.result { return result }
                s.continuation = continuation
                return nil
            }
            if let done { continuation.resume(returning: done) }
        }
    }

    func settle(_ result: Result<T, any Error>) {
        let continuation = state.withLock { s -> CheckedContinuation<Result<T, any Error>, Never>? in
            guard case .none = s.result else { return nil }
            s.result = result
            defer { s.continuation = nil }
            return s.continuation
        }
        continuation?.resume(returning: result)
    }
}
