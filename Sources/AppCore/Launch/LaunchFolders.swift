import VFS

/// The folders that the first window opens with: `-leftFolder <path> -rightFolder <path>`, each an absolute path or one
/// from `~`. The single hyphen makes AppKit take the path for a setting and not for a document to open.
struct LaunchFolders {
    let left: VFSPath
    let right: VFSPath

    /// nil when the arguments name neither. The home folder stands in for one that is missing or not such a path.
    init?(arguments: [String], homeFolder: VFSPath) {
        guard arguments.contains("-leftFolder") || arguments.contains("-rightFolder") else { return nil }
        func folder(_ name: String) -> VFSPath {
            guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count,
                let typed = TypedPath(arguments[index + 1]), typed.start != .folder, typed.ascents == 0
            else { return homeFolder }
            let start = typed.start == .home ? homeFolder : .root
            return (try? typed.names.reduce(start) { try $0.appending($1) }) ?? homeFolder
        }
        left = folder("-leftFolder")
        right = folder("-rightFolder")
    }
}
