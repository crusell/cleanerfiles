import AppCore
import AppKit
import UniformTypeIdentifiers

extension Applications {
    /// Those that are installed on this Mac.
    static func workspace() -> Applications {
        Applications { type in
            let workspace = NSWorkspace.shared
            let preferred = workspace.urlForApplication(toOpen: type)
            let others = workspace.urlsForApplications(toOpen: type).filter { $0 != preferred }
                .map(Application.init(at:)).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return (preferred.map { [Application(at: $0)] } ?? []) + others
        } open: { files, application in
            // The system tells the user itself when the app cannot be opened.
            NSWorkspace.shared.open(
                files, withApplicationAt: application.url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

extension Application {
    /// Named as in the Finder, without the extension that some users let it show.
    init(at url: URL) {
        let name = FileManager.default.displayName(atPath: url.path(percentEncoded: false))
        self.init(url: url, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
    }
}
