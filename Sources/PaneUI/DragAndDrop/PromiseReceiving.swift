import AppKit

/// What a drop needs of `NSFilePromiseReceiver`, so that tests need no app that has promised files.
protocol PromiseReceiving: AnyObject {
    var fileTypes: [String] { get }
    /// Empty before `receive`.
    var fileNames: [String] { get }
    /// macOS 27 ends the app when this is called outside the callback in which the drop is performed (ui.md section 4.3).
    /// `reader` is called on the queue, once for each file.
    func receive(in folder: URL, on queue: OperationQueue, reader: @escaping @Sendable (URL, (any Error)?) -> Void)
}

extension NSFilePromiseReceiver: PromiseReceiving {
    func receive(in folder: URL, on queue: OperationQueue, reader: @escaping @Sendable (URL, (any Error)?) -> Void) {
        receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue, reader: reader)
    }
}

/// The files of all receivers of one drop. Lives until the last of them has reported.
@MainActor final class PromiseReception {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "org.crusell.cleanerfiles.promises"
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private var receivers: [any PromiseReceiving]
    /// How many files each of them has still to report.
    private var missing: [Int]
    /// How many of them have still to report a file.
    private var unfinished: Int
    private var received: [URL] = []
    private var failed = 0
    private let completion: (_ received: [URL], _ failed: Int) -> Void

    /// `completion` is called once, after `start` has returned.
    init(_ receivers: [any PromiseReceiving], completion: @escaping (_ received: [URL], _ failed: Int) -> Void) {
        self.receivers = receivers
        missing = receivers.map { _ in 0 }
        unfinished = receivers.count
        self.completion = completion
    }

    /// Asks for the files before it returns.
    func start(in folder: URL) {
        for (index, receiver) in receivers.enumerated() {
            receiver.receive(in: folder, on: Self.queue) { url, error in
                let url = error == nil ? url : nil
                Task { @MainActor in self.report(url, from: index) }
            }
            // An old kind of promise has several files. Reports come after this, because they wait for the main actor.
            missing[index] = max(1, receiver.fileNames.count)
        }
    }

    private func report(_ url: URL?, from index: Int) {
        guard !receivers.isEmpty else { return }
        if let url { received.append(url) } else { failed += 1 }
        missing[index] -= 1
        // One that reports more files than it has named does not count for another one.
        if missing[index] == 0 { unfinished -= 1 }
        guard unfinished == 0 else { return }
        // They may hold what holds this.
        receivers = []
        completion(received, failed)
    }
}
