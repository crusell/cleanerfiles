// swift-tools-version: 6.4
import PackageDescription

// The module graph of docs/architecture.md section 3. Building on Linux is unproven until spike S8 has run.
// A plain `swift build` only warns about an import of an undeclared module. To make it an error, run
// `swift build --explicit-target-dependency-import-check error`.

let swiftSettings: [SwiftSetting] =
    Context.environment["CFM_WARNINGS_AS_ERRORS"] == "1" ? [.treatAllWarnings(as: .error)] : []

/// Drops the XPC peer requirement (security.md section 13.1). Only scripts/bundle.sh sets the variable, for a debug
/// bundle that is signed ad hoc. It is read here, when the manifest is evaluated, and never by the app or the engine.
let peerSettings: [SwiftSetting] =
    Context.environment["CFM_ADHOC_PEERS"] == "1"
    ? [.define("CFM_ADHOC_PEERS", .when(configuration: .debug))] : []

/// A library module and its test target, which can need more than the module does. Every module except `Diagnostics` itself may import `Diagnostics`.
func module(
    _ name: String, _ dependencies: [Target.Dependency] = [], tests: [Target.Dependency] = [],
    resources: [Resource]? = nil, settings: [SwiftSetting] = []
) -> [Target] {
    let diagnostics: [Target.Dependency] = name == "Diagnostics" ? [] : ["Diagnostics"]
    return [
        .target(
            name: name, dependencies: dependencies + diagnostics, resources: resources,
            swiftSettings: swiftSettings + settings),
        .testTarget(
            name: "\(name)Tests",
            dependencies: (name == "TestSupport" ? ["TestSupport"] : [.byName(name: name), "TestSupport"]) + tests,
            swiftSettings: swiftSettings),
    ]
}

/// An executable that contains an entry point only and calls into one library module.
func executable(
    _ name: String, _ dependencies: Target.Dependency..., linkerSettings: [LinkerSetting] = []
) -> Target {
    .executableTarget(
        name: name, dependencies: dependencies, swiftSettings: swiftSettings, linkerSettings: linkerSettings)
}

/// A bare executable has no bundle, so its Info.plist, and with it its signing identifier, is embedded in the binary.
let askpassInfoPlist = LinkerSetting.unsafeFlags(
    ["-sectcreate", "__TEXT", "__info_plist", "\(Context.packageDirectory)/scripts/Askpass-Info.plist"]
        .flatMap { ["-Xlinker", $0] },
    .when(platforms: [.macOS])
)

// The journal's SQLite: the system module on macOS, a system-library target on Linux.
#if os(Linux)
    let sqlite: [Target.Dependency] = ["CSQLite"]
#else
    let sqlite: [Target.Dependency] = []
#endif

// In shipped code used by FTPBackend only (ADR 0007). The engine tests use it for their in-process FTP server.
let nio: [Target.Dependency] = [
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOSSL", package: "swift-nio-ssl"),
]

var targets: [Target] = [
    module("VFS"),
    module("Diagnostics"),
    // TransferEngine, to see on a disk what it asks for.
    module("LocalFS", ["VFS"], tests: ["TransferEngine"]),
    module("SSHTransport", ["VFS"]),
    // FTPBackend and S3Backend for a transfer between two servers. LocalFS, SyncEngine and WebDAVBackend for the sync
    // suites, which are here because only this target can import SyncEngine and SFTPBackend on Linux as well as on macOS.
    module(
        "SFTPBackend", ["SSHTransport"],
        tests: ["FTPBackend", "S3Backend", "WebDAVBackend", "TransferEngine", "LocalFS", "SyncEngine"]),
    module("SCPBackend", ["SSHTransport"], tests: ["TransferEngine"]),
    module("FTPBackend", ["VFS"] + nio, tests: ["TransferEngine"]),
    module("HTTPTransport", ["VFS"]),
    module("S3Backend", ["HTTPTransport"], tests: ["TransferEngine"]),
    // The other two for a transfer between two servers.
    module("WebDAVBackend", ["HTTPTransport"], tests: ["FTPBackend", "TransferEngine"]),
    module("TransferEngine", ["VFS", "EngineProtocol"] + sqlite),
    module("SyncEngine", ["TransferEngine", "EngineProtocol"]),
    module("EngineProtocol", ["VFS"]),
    // Apart from TestSupport, because the debug engine uses it and must not link Testing. TestSupportTests covers it.
    [.target(name: "InMemoryFS", dependencies: ["VFS"], swiftSettings: swiftSettings)],
    module("TestSupport", ["VFS", "InMemoryFS"], resources: [.copy("Fixtures")]),
    [executable("cfm-askpass", "SSHTransport", linkerSettings: [askpassInfoPlist])],
].flatMap { $0 }

#if os(Linux)
    targets.append(.systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]))
#else
    targets += [
        [.binaryTarget(name: "CArchive", path: "Vendor/CArchive.xcframework")],
        // The three to copy hostile archives to a disk with a real job.
        module(
            "ArchiveBackend", ["VFS", "CArchive"], tests: ["TransferEngine", "LocalFS", "EngineProtocol"]),
        module(
            "EngineService",
            [
                "EngineProtocol", "TransferEngine", "SyncEngine", "SFTPBackend", "SCPBackend", "FTPBackend",
                "S3Backend", "WebDAVBackend", "ArchiveBackend", "LocalFS",
                "InMemoryFS", "SSHTransport",
            ],
            // nio for an in-process FTP server, AppCore for a real PromptCoordinator, TerminalUI for the pty of a terminal.
            tests: nio + ["AppCore", "TerminalUI"],
            settings: peerSettings
        ),
        module("EngineClient", ["EngineProtocol"], settings: peerSettings),
        module("ConnectionStore", ["VFS"]),
        module("Credentials", tests: ["VFS"]),
        // TransferEngine, to undo on a disk what it has done.
        module(
            "AppCore", ["EngineClient", "LocalFS", "ConnectionStore", "Credentials"], tests: ["TransferEngine"]),
        module("PaneUI", ["AppCore"], resources: [.process("Resources")]),
        module(
            "TerminalUI", ["AppCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        module("AppUI", ["PaneUI", "TerminalUI"], resources: [.process("Resources")]),
        [
            // Credentials in this one and in EngineProbe for the check of the keychain in debug builds.
            executable("CleanerFiles", "AppUI", "Credentials"),
            executable("CleanerFilesEngine", "EngineService"),
            // AppCore, because the crash scenario shows its folder in the real models.
            executable("EngineProbe", "AppCore", "Credentials"),
            // Runs the scripts and checks the property lists under scripts/.
            .testTarget(name: "ScriptsTests", swiftSettings: swiftSettings),
        ],
    ].flatMap { $0 }
#endif

var dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
    // Our fork: branch session-resumption, based on 2.39.1.
    .package(
        url: "https://github.com/crusell/swift-nio-ssl.git", revision: "81456e4407b53387452ae7e07fb82eb8c76fa587"),
]
#if os(macOS)
    // No traits: its default one is for pictures on other systems.
    dependencies.append(
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6", traits: []))
#endif

let package = Package(
    name: "CleanerFiles",
    defaultLocalization: "en-GB",
    platforms: [.macOS("27.0")],
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
