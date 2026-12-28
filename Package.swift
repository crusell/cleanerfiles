// swift-tools-version: 6.4
import PackageDescription

// The module graph of docs/architecture.md section 3. Building on Linux is unproven until spike S8 has run.
// A plain `swift build` only warns about an import of an undeclared module. To make it an error, run
// `swift build --explicit-target-dependency-import-check error`.

let swiftSettings: [SwiftSetting] =
    Context.environment["CFM_WARNINGS_AS_ERRORS"] == "1" ? [.treatAllWarnings(as: .error)] : []

/// A library module and its test target. Every module except `Diagnostics` itself may import `Diagnostics`.
func module(_ name: String, _ dependencies: [Target.Dependency] = []) -> [Target] {
    let diagnostics: [Target.Dependency] = name == "Diagnostics" ? [] : ["Diagnostics"]
    return [
        .target(name: name, dependencies: dependencies + diagnostics, swiftSettings: swiftSettings),
        .testTarget(name: "\(name)Tests", dependencies: [.byName(name: name)], swiftSettings: swiftSettings),
    ]
}

/// An executable that contains an entry point only and calls into one library module.
func executable(_ name: String, _ dependency: Target.Dependency) -> Target {
    .executableTarget(name: name, dependencies: [dependency], swiftSettings: swiftSettings)
}

// The journal's SQLite: the system module on macOS, a system-library target on Linux.
#if os(Linux)
    let sqlite: [Target.Dependency] = ["CSQLite"]
#else
    let sqlite: [Target.Dependency] = []
#endif

var targets: [Target] = [
    module("VFS"),
    module("Diagnostics"),
    module("LocalFS", ["VFS"]),
    module("SSHTransport", ["VFS"]),
    module("SFTPBackend", ["SSHTransport"]),
    module("SCPBackend", ["SSHTransport"]),
    module("FTPBackend", ["VFS"]),
    module("HTTPTransport", ["VFS"]),
    module("S3Backend", ["HTTPTransport"]),
    module("WebDAVBackend", ["HTTPTransport"]),
    module("TransferEngine", ["VFS"] + sqlite),
    module("SyncEngine", ["TransferEngine"]),
    module("EngineProtocol", ["VFS"]),
    module("TestSupport", ["VFS"]),
    [executable("cfm-askpass", "SSHTransport")],
].flatMap { $0 }

#if os(Linux)
    targets.append(.systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]))
#else
    targets += [
        module("ArchiveBackend", ["VFS"]),
        module(
            "EngineService",
            [
                "EngineProtocol", "TransferEngine", "SyncEngine", "SFTPBackend", "SCPBackend", "FTPBackend",
                "S3Backend", "WebDAVBackend", "ArchiveBackend", "LocalFS",
            ]
        ),
        module("EngineClient", ["EngineProtocol"]),
        module("ConnectionStore", ["VFS"]),
        module("Credentials"),
        module("AppCore", ["EngineClient", "LocalFS", "ConnectionStore", "Credentials"]),
        module("PaneUI", ["AppCore"]),
        module("TerminalUI", ["AppCore"]),
        module("AppUI", ["PaneUI", "TerminalUI"]),
        [
            executable("CleanerFiles", "AppUI"),
            executable("CleanerFilesEngine", "EngineService"),
        ],
    ].flatMap { $0 }
#endif

let package = Package(
    name: "CleanerFiles",
    platforms: [.macOS("27.0")],
    targets: targets,
    swiftLanguageModes: [.v6]
)
