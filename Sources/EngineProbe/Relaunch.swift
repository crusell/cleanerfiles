#if DEBUG
    import AppCore
    import EngineClient
    import EngineProtocol
    import Foundation
    import VFS

    /// The scenario `relaunch`: shows a folder of the debug connection in the models of a pane, waits for the caller to
    /// kill the engine, and connects again at once.
    @MainActor
    final class Relaunch {
        private let spec = DebugConnection.spec(fileCount: 2_500)
        private let client: EngineClient
        private let connections = ConnectionStates()
        private let listing = ListingModel()
        private let router: EngineEventRouter
        private var shown: PaneState?

        init(_ hello: Hello) {
            client = EngineClient(hello: hello)
            router = EngineEventRouter(connections: connections) { [listing, spec] in
                [(.connection(spec.id), listing)]
            }
        }

        func run(hold: Double) async throws {
            defer { client.close() }
            let (interruptions, sink) = AsyncStream.makeStream(of: Void.self)
            let statuses = Task {
                for await update in client.updates {
                    router.receive(update)
                    if update == .status(.interrupted) {
                        let isDisconnected = listing.state == .disconnected(.engineRestarted)
                        try Reporter.line(
                            "interrupted",
                            [
                                "time": Date().timeIntervalSince1970,
                                "name": isDisconnected ? "disconnected" : "\(listing.state)",
                            ])
                        sink.yield()
                    }
                    try showPane()
                }
            }
            let changes = listing.changes
            let panes = Task {
                for await _ in changes { try showPane() }
            }
            defer {
                statuses.cancel()
                panes.cancel()
            }

            connections.add(spec.id)
            try await connect()
            listing.list(.root, on: RemoteFileSystem(id: .connection(spec.id), client: client))
            try await waitUntilLoaded()
            try await Task.sleep(for: .seconds(hold))
            let first = try await Scenarios.engine(of: client)
            try Reporter.line("hello", ["processID": Int(first.processID)])

            for await _ in interruptions.prefix(1) {}
            let start = ContinuousClock.now
            try await connect()
            try await waitUntilLoaded()
            let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
            try Reporter.line(
                "relaunched",
                [
                    "processID": Int(try await Scenarios.engine(of: client).processID), "milliseconds": milliseconds,
                    "entries": listing.entries.count,
                ])
        }

        /// The engine does not report the state of the debug connection, so this does. A listing that is disconnected
        /// starts again when it hears of `connected`.
        private func connect() async throws {
            _ = try await client.send(.connect(spec, certificatePin: nil))
            router.receive(
                .event(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: .connected))))
        }

        private func waitUntilLoaded() async throws {
            let changes = listing.changes
            if listing.state == .loaded { return }
            for await update in changes {
                switch update.state {
                case .loaded: return
                case .error, .disconnected: throw ProbeFailure(description: "\(update.state)")
                case .idle, .loading, .partial: break
                }
            }
        }

        private func showPane() throws {
            var condition = PaneCondition(listing: listing.state, fileSystem: .connection(spec.id))
            condition.isRefreshing = listing.isRefreshing
            condition.connection = connections.states[spec.id]
            condition.entryCount = listing.entries.count
            condition.visibleCount = listing.order.count
            condition.isWaitingForService = connections.isWaitingForService
            guard condition.paneState != shown else { return }
            shown = condition.paneState
            try Reporter.line("pane", ["name": "\(condition.paneState)"])
        }
    }
#endif
