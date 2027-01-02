import Foundation
import Observation
import UniformTypeIdentifiers
import VFS

/// An app of this Mac.
public struct Application: Hashable, Sendable {
    public let url: URL
    public let name: String

    public init(url: URL, name: String) {
        self.url = url
        self.name = name
    }
}

/// The apps of Open With, the same object in all windows. It asks the system once for each type of file, because the menu
/// is built anew at every change of the selection. AppCore does not import AppKit, so the app passes what it needs.
@MainActor @Observable
public final class Applications {
    /// More items than this get no list, because the kind of each has to be looked at.
    static let itemLimit = 100

    /// Those that open files of this type, the default one first.
    @ObservationIgnored private let find: (UTType) -> [Application]
    @ObservationIgnored let open: ([URL], Application) -> Void
    @ObservationIgnored private var found: [UTType: [Application]] = [:]
    /// Counts the calls of `forget`, so that a menu is built again.
    private var forgotten = 0
    @ObservationIgnored private var kinds = KindText()

    public init(
        find: @escaping @MainActor (UTType) -> [Application] = { _ in [] },
        open: @escaping @MainActor ([URL], Application) -> Void = { _, _ in }
    ) {
        self.find = find
        self.open = open
    }

    /// The user can have installed or removed an app.
    public func forget() {
        found = [:]
        forgotten += 1
    }

    /// Those that open every one of the items, in the order for the first.
    func applications(for entries: [Entry]) -> [Application] {
        _ = forgotten
        var types: [UTType] = []
        for entry in entries {
            let type = type(of: entry)
            if !types.contains(type) { types.append(type) }
        }
        guard let first = types.first else { return [] }
        return types.dropFirst().reduce(applications(for: first)) { common, type in
            let others = Set(applications(for: type))
            return common.filter(others.contains)
        }
    }

    private func applications(for type: UTType) -> [Application] {
        if let known = found[type] { return known }
        let new = find(type)
        found[type] = new
        return new
    }

    /// A link counts as what its name says, because nobody has looked where it leads.
    private func type(of entry: Entry) -> UTType {
        guard entry.kind == .symlink else { return kinds.type(for: entry) }
        let pathExtension = (entry.name.display as NSString).pathExtension
        return UTType(filenameExtension: pathExtension) ?? .data
    }
}
