import EngineProtocol
import VFS

/// What a new window has of the settings. Later each window goes its own way.
struct WindowDefaults: Equatable {
    let density: Density
    let listTextSize: Int
    let showsTabBar: Bool
    let showsHiddenFiles: Bool

    @MainActor init(_ settings: SettingsModel) {
        density = settings.density
        listTextSize = settings.listTextSize
        showsTabBar = settings.showsTabBar
        showsHiddenFiles = settings.showsHiddenFiles
    }

    /// With `old` only what differs from it.
    @MainActor func apply(to window: WindowModel, changedFrom old: WindowDefaults? = nil) {
        if density != old?.density { window.density = density }
        if listTextSize != old?.listTextSize { window.listTextSize = listTextSize }
        if showsTabBar != old?.showsTabBar { window.showsTabBar = showsTabBar }
        if showsHiddenFiles != old?.showsHiddenFiles { window.showsHiddenFiles = showsHiddenFiles }
    }
}

extension SettingsModel {
    func newTab(at location: Location) -> TabModel {
        let tab = TabModel(location: location)
        tab.viewMode = viewMode
        tab.foldersFirst = foldersFirst
        return tab
    }

    /// The options of a copy or move that the user starts. Any other job stays as it is. `policy` is nil where the
    /// setting decides what happens when a file exists.
    func spec(
        _ operation: JobSpec.Operation, policy: ConflictPolicy?, origin: JobSpec.Origin = .user,
        destinationIsHeld: Bool? = nil
    ) -> JobSpec {
        var spec = JobSpec(
            operation: operation, conflictPolicy: policy ?? .ask, origin: origin, destinationIsHeld: destinationIsHeld)
        switch operation {
        case .copy(_, let destination), .move(_, let destination):
            spec.conflictPolicy = policy ?? whenFileExists
            spec.preserveModified = preservesModified
            spec.preservePermissions = preservesPermissions
            if verifiesUploads, destination.fileSystem.connectionID != nil { spec.verification = .checksum }
        default: break
        }
        return spec
    }
}
