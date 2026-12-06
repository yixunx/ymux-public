#if !canImport(Combine)
import Foundation

// LINUX ONLY: the small part of Combine that YmuxCore and its tests use, so that
// `Coordinator` stays an `ObservableObject` with `@Published` properties on Linux.
// macOS compiles none of this and uses Combine itself. Like Combine, everything here
// delivers synchronously on the thread that changes the value.
//
// - `ObservableObject` and `ObservableObjectPublisher`: classes declare their own
//   `objectWillChange` (Combine synthesizes it; this shim can't).
// - `@Published`: a change sends `objectWillChange`, then its `$` publisher, before the
//   new value is stored, as in Combine. `$value` sends the current value on subscribing.
// - Operators: `sink(receiveValue:)`, `map`, `compactMap`, `dropFirst`.

/// Cancels a subscription when cancelled or released.
public final class AnyCancellable: Hashable {
    private var cancelAction: (() -> Void)?
    public init(_ cancel: @escaping () -> Void) { cancelAction = cancel }
    public func cancel() { let action = cancelAction; cancelAction = nil; action?() }
    public func store(in set: inout Set<AnyCancellable>) { set.insert(self) }
    deinit { cancel() }
    public static func == (a: AnyCancellable, b: AnyCancellable) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

public protocol Publisher {
    associatedtype Output
    /// Calls `receive` for each value until the returned subscription is cancelled.
    func subscribe(_ receive: @escaping (Output) -> Void) -> AnyCancellable
}

public extension Publisher {
    func sink(receiveValue: @escaping (Output) -> Void) -> AnyCancellable { subscribe(receiveValue) }
    func map<T>(_ transform: @escaping (Output) -> T) -> AnyPublisher<T> {
        AnyPublisher { receive in subscribe { receive(transform($0)) } }
    }
    func compactMap<T>(_ transform: @escaping (Output) -> T?) -> AnyPublisher<T> {
        AnyPublisher { receive in subscribe { if let value = transform($0) { receive(value) } } }
    }
    func dropFirst(_ count: Int = 1) -> AnyPublisher<Output> {
        AnyPublisher { receive in
            var remaining = count
            return subscribe { if remaining > 0 { remaining -= 1 } else { receive($0) } }
        }
    }
}

public struct AnyPublisher<Output>: Publisher {
    private let start: (@escaping (Output) -> Void) -> AnyCancellable
    public init(_ start: @escaping (@escaping (Output) -> Void) -> AnyCancellable) { self.start = start }
    public func subscribe(_ receive: @escaping (Output) -> Void) -> AnyCancellable { start(receive) }
}

/// The subscribers of one subject, in subscription order.
final class Subscribers<Output> {
    private var next = 0
    private var receivers: [(id: Int, receive: (Output) -> Void)] = []
    func add(_ receive: @escaping (Output) -> Void) -> AnyCancellable {
        next += 1
        let id = next
        receivers.append((id, receive))
        return AnyCancellable { [weak self] in self?.receivers.removeAll { $0.id == id } }
    }
    func send(_ value: Output) { for receiver in receivers { receiver.receive(value) } }
}

public final class ObservableObjectPublisher: Publisher {
    public typealias Output = Void
    private let subscribers = Subscribers<Void>()
    public init() {}
    public func send() { subscribers.send(()) }
    public func subscribe(_ receive: @escaping (Void) -> Void) -> AnyCancellable { subscribers.add(receive) }
}

public protocol ObservableObject: AnyObject {
    var objectWillChange: ObservableObjectPublisher { get }
}

@propertyWrapper public struct Published<Value> {
    final class Storage {
        var value: Value
        let subscribers = Subscribers<Value>()
        init(_ value: Value) { self.value = value }
    }

    public struct Publisher: YmuxCore.Publisher {
        let storage: Storage
        public func subscribe(_ receive: @escaping (Value) -> Void) -> AnyCancellable {
            let subscription = storage.subscribers.add(receive)
            receive(storage.value)
            return subscription
        }
    }

    private let storage: Storage
    public init(wrappedValue: Value) { storage = Storage(wrappedValue) }

    @available(*, unavailable, message: "@Published is only available on properties of classes")
    public var wrappedValue: Value {
        get { fatalError("@Published is only available on properties of classes") }
        set { fatalError("@Published is only available on properties of classes") }
    }
    public var projectedValue: Publisher { Publisher(storage: storage) }

    public static subscript<Object: ObservableObject>(_enclosingInstance object: Object,
                                                      wrapped wrappedKeyPath: ReferenceWritableKeyPath<Object, Value>,
                                                      storage storageKeyPath: ReferenceWritableKeyPath<Object, Self>) -> Value {
        get { object[keyPath: storageKeyPath].storage.value }
        set {
            let storage = object[keyPath: storageKeyPath].storage
            object.objectWillChange.send()
            storage.subscribers.send(newValue)
            storage.value = newValue
        }
    }
}
#endif
