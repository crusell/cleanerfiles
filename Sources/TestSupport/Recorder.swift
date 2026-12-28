import Synchronization

/// Collects what a closure reports, from any thread.
package final class Recorder<Element: Sendable>: Sendable {
    private let storage = Mutex<[Element]>([])

    package init() {}

    package var values: [Element] { storage.withLock { $0 } }
    package func append(_ value: Element) { storage.withLock { $0.append(value) } }
}
