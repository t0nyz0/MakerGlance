/// One refresh requested by the latest successful connection.
public struct ConnectionRefresh {
    public enum Scope: Equatable {
        case privateFeeds
        case full
    }

    private var pending: (generation: UInt64, scope: Scope)?

    public init() {}
    public var isPending: Bool { pending != nil }

    public mutating func request(_ scope: Scope, generation: UInt64) {
        pending = (generation, scope)
    }

    public mutating func cancel() {
        pending = nil
    }

    public mutating func readyScope(generation: UInt64, ready: Bool) -> Scope? {
        guard let request = pending else { return nil }
        guard request.generation == generation else {
            cancel()
            return nil
        }
        return ready ? request.scope : nil
    }

    public mutating func started(_ scope: Scope, generation: UInt64) {
        guard let request = pending, request.generation == generation else { return }
        if scope == .full || request.scope == scope { cancel() }
    }
}
