// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

/// Bridges a callback to a cancellable asynchronous wait.
package enum AsyncReply {
    /// The registered operation did not reply before the deadline.
    package struct TimedOut: Error, Sendable {}

    /// Waits for the first reply and ignores later callbacks.
    ///
    /// Cancellation and timeout end the local wait. The registered operation
    /// can still complete after either event.
    ///
    /// - Parameters:
    ///   - timeout: Maximum wait after registration returns, or `nil` for no deadline.
    ///   - register: Installs the callback synchronously and may invoke it immediately.
    /// - Returns: The first successful value if the operation succeeds.
    /// - Throws: The callback error, `CancellationError`, or `TimedOut`.
    package static func wait<Value: Sendable>(
        timeout: Duration? = nil,
        register: (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream<Value, any Error>.makeStream()
        register { result in
            switch result {
            case .success(let value):
                continuation.yield(value)
                continuation.finish()
            case .failure(let error):
                continuation.finish(throwing: error)
            }
        }
        let timer = timeout.map { duration in
            Task {
                do { try await Task.sleep(for: duration) } catch { return }
                continuation.finish(throwing: TimedOut())
            }
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            for try await value in stream {
                return value
            }
            // The stream is only finished without a value by cancellation.
            throw CancellationError()
        } onCancel: {
            continuation.finish(throwing: CancellationError())
        }
    }
}
