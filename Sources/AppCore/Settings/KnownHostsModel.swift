import EngineProtocol
import Observation
import VFS

/// The sheet of Manage Known Hosts… (ui.md section 9.11): the hosts whose key the user trusts, which only the engine
/// reads and writes.
@MainActor @Observable public final class KnownHostsModel: Identifiable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let host: KnownHost
        public var id: String { "\(host.hostPattern) \(host.keyType) \(host.fingerprint)" }
    }

    /// nil until the engine has answered.
    public private(set) var rows: [Row]?
    /// The last list or Forget did not work.
    public private(set) var hasFailed = false
    public var selection: Set<Row.ID> = []

    @ObservationIgnored private let coordinator: PromptCoordinator

    init(coordinator: PromptCoordinator) { self.coordinator = coordinator }

    public func load() async {
        hasFailed = false
        await reload()
    }

    /// One request for each selected row, and then the list as the engine has it.
    public func forgetSelection() async {
        hasFailed = false
        // The selection can change while the engine answers, and the user has confirmed this one.
        let confirmed = (rows ?? []).filter { selection.contains($0.id) }
        for row in confirmed {
            guard (try? await coordinator.send(.forgetKnownHost(row.host))) != nil else {
                hasFailed = true
                break
            }
        }
        await reload()
    }

    private func reload() async {
        guard case .knownHosts(let hosts) = try? await coordinator.send(.listKnownHosts) else {
            hasFailed = true
            return
        }
        // The file can name the same key twice, and Forget takes both.
        var seen: Set<Row.ID> = []
        let rows = hosts.map(Row.init).filter { seen.insert($0.id).inserted }
        self.rows = rows
        selection.formIntersection(seen)
    }
}
