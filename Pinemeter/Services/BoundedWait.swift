//
//  BoundedWait.swift
//  Pinemeter
//

import Foundation

/// Waits a limited time for work that may never finish.
///
/// A task group cannot do this: it waits for every child before it returns, so
/// one child that ignores cancellation holds the caller for good.
enum BoundedWait {
    /// The task's value, or `nil` when `limit` seconds pass first. The task is
    /// left running either way, so its result still lands.
    static func value<T: Sendable>(of task: Task<T, Never>, within limit: TimeInterval) async -> T? {
        guard limit > 0 else { return nil }
        let (stream, continuation) = AsyncStream.makeStream(of: T?.self, bufferingPolicy: .bufferingOldest(1))
        Task {
            continuation.yield(await task.value)
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(limit))
            continuation.yield(nil)
            continuation.finish()
        }
        defer { timer.cancel() }
        for await first in stream { return first }
        return nil
    }
}
