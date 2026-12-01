import Foundation

/// Holds the write turn from reading the current UI state through the SQLite
/// commit and acceptance of that state. Fetches can proceed independently.
@MainActor
public final class LibraryWriteQueue {
    private var writing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func perform<Result: Sendable>(_ write: @MainActor () async throws -> Result) async throws -> Result {
        if writing {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            writing = true
        }
        defer {
            if waiters.isEmpty { writing = false }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await write()
    }
}
