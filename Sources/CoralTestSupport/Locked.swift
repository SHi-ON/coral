import Synchronization

/// A value that a test changes while a fake is in use.
public final class Locked<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>

    public init(_ value: sending Value) { mutex = Mutex(value) }

    public var value: Value { mutex.withLock { $0 } }

    public func update<Result: Sendable>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        var result: Swift.Result<Result, any Error>?
        mutex.withLock { value in result = Swift.Result { try body(&value) } }
        return try! result!.get()
    }
}
