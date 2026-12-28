# 0016: Toolchain and dependency policy

## Status

Accepted, 2026-12-28. Spike S8 confirmed the Linux half of the toolchain (Swift 6.4 on Linux arm64 for the portable modules), except the import check, which works on macOS only. Spike S13 confirmed the script-built bundle and spike S9 the static linking of libarchive, both without a Developer ID signature or notarisation, which are open.

## Context

The project starts with no code. Every module, every contributor and every automated agent needs the same answers to a small set of questions: which compiler, which language mode, how the code is organised into build targets, how it is formatted, what counts as a clean build, and which third-party code may be added. Deciding these once avoids later rework, in particular around Swift concurrency checking, which is expensive to switch on late.

Terms used below. **Swift 6 language mode** is the compiler mode in which data-race safety ("strict concurrency") violations are errors instead of warnings. **SwiftPM** is the Swift Package Manager; a **package** is described by `Package.swift` and contains **targets** (modules). An **executable target** is a SwiftPM target with an entry point: the app (`CleanerFiles`), the XPC service (`CleanerFilesEngine`), the `cfm-askpass` tool and the test helper `EngineProbe`. A **bundle script** is a shell script that assembles an app bundle from built executables and signs it. A **portable module** is one that architecture.md section 3 requires to build on Linux arm64. **Pinning** a dependency means fixing the exact version that is built.

Fixed inputs from the product owner (architecture.md section 1): macOS 27 minimum, Apple silicon only, Developer ID distribution, permissive licences with LGPL only when dynamically linked, no GPL or AGPL in the shipped app.

Facts from research ([research/platform.md](../research/platform.md) section 1, [research/testing.md](../research/testing.md) section 5): Xcode 27 includes Swift 6.4 and runs only on Apple silicon. With a deployment target of macOS 27.0 or later, Xcode's standard architectures no longer include x86_64. The hosted CI image `xcode-27` runs macOS 27.0.1, and tests built for a later deployment target cannot run on it.

## Decision

1. **Compiler.** Swift 6.4 from Xcode 27, which also supplies the macOS 27 SDK and the tools the scripts call (`codesign`, `notarytool`, `xcstringstool`, `actool`). `Package.swift` declares `swift-tools-version: 6.4`. Moving to a newer Xcode or Swift minor version is a deliberate change made in one commit for the whole repository.
2. **Language mode.** Swift 6 language mode, and therefore strict concurrency checking, in every module from the first commit, including test targets and executable targets (and `SWIFT_VERSION = 6` in the extensions' Xcode project). No module opts down to Swift 5 mode. `@unchecked Sendable` and `nonisolated(unsafe)` each need a comment that states why the use is safe.
3. **Actor isolation defaults.** Package modules keep the compiler's default (nonisolated). The types that architecture.md section 9 lists as main-actor types are annotated with `@MainActor` explicitly; value types and protocols in `AppCore` stay nonisolated. The build settings that change defaults (`SWIFT_DEFAULT_ACTOR_ISOLATION`, `SWIFT_APPROACHABLE_CONCURRENCY`) are left off, so that the code reads the same on macOS and on Linux. The sibling apps set `.defaultIsolation(MainActor.self)` on their app target; this project does not, because most of its targets are not main-actor code.
4. **Code organisation (revised 2026-12-28 to match the sibling apps).** One SwiftPM package at the repository root holds everything: the library modules listed in architecture.md section 3 and the executable targets `CleanerFiles`, `CleanerFilesEngine`, `cfm-askpass` and `EngineProbe`, each of which contains only an entry point and depends on library modules. There is no Xcode project for the app. `scripts/bundle.sh` assembles and signs `CleanerFiles.app` from `swift build` products, with the `Info.plist` files and entitlements files kept under `scripts/` (architecture.md section 3). Scripts live in the lowercase directory `scripts/` and use the siblings' names where the siblings have one: `bundle.sh`, `release.sh`, `perf-gate.sh`, `measure.sh`. The only Xcode project is `Extensions/CleanerFilesExtensions.xcodeproj`, introduced in roadmap milestone 8 for the two app extensions and the UI smoke test bundle ([ADR 0015](0015-finder-mounting-deferred-extensions-scope.md)). `swift build` and `swift test` cover all logic without Xcode. A script-assembled bundle of SwiftPM products works as an app with an XPC service (spike S13).
5. **Tests.** Swift Testing for unit and integration tests; XCUITest only for the UI smoke tier ([ADR 0014](0014-test-infrastructure.md)).
6. **Formatting.** `swift format` (swift-format, part of the Swift toolchain) with the configuration file `.swift-format` checked in at the repository root. Starting values: line length 120, indentation 4 spaces, all other rules at their defaults. `swift format lint --strict` must pass before a change is complete; formatting is never mixed into unrelated changes.
7. **Warnings.** A build with any compiler warning in our own modules fails in CI. This is switched on by the environment variable `CFM_WARNINGS_AS_ERRORS=1`, which `Package.swift` reads to add the "treat all warnings as errors" setting to our targets only; the extensions' Xcode project sets `SWIFT_TREAT_WARNINGS_AS_ERRORS` and `GCC_TREAT_WARNINGS_AS_ERRORS`. Local builds without the variable show warnings but do not fail, so that work in progress stays buildable.
8. **Deployment target and architecture.** Minimum deployment target macOS 27.0 exactly (not a later 27.x), arm64 only. `Package.swift` declares `.macOS("27.0")`. Because the minimum is the current major version, the code contains no availability checks for older systems.
9. **Dependency policy.**
   - Allowed licences for anything shipped in the app: MIT, BSD (including 0BSD), Apache-2.0, ISC, the curl licence, zlib, the bzip2 licence, Unicode-3.0, CC0 and public domain. 0BSD, the bzip2 licence, Unicode-3.0 and CC0 were added on 2026-12-28 by the product owner for the bundled libarchive (`M7-T01`); all four are permissive. LGPL only when the library is dynamically linked. No GPL and no AGPL.
   - The complete list of v1 dependencies is the table in architecture.md section 3. Adding a dependency, including a test-only or build-only package dependency, needs a new ADR that names the licence, the maintainer activity, the modules that use it and what it would cost to remove.
   - Tools that are run but not linked or shipped (test servers in containers, toxiproxy, Colima) are not dependencies in this sense. They may have any licence, must be recorded in testing.md, and their code must never be copied into the repository.
   - Every package dependency is pinned to an exact version in `Package.swift` (`exact:`), or to a revision for our fork of swift-nio-ssl. `Package.resolved` is committed. CI fails when resolving changes that file.
   - Sparkle ([ADR 0019](0019-auto-update-sparkle.md)) is a dependency in the root `Package.swift` like the others, pinned with `exact:`, as in the sibling apps. Only the `CleanerFiles` executable target depends on it, and the manifest declares it only when evaluated on macOS, so the Linux build never resolves it. It is the only dependency delivered as a prebuilt binary; its package manifest carries the checksum of that binary.
   - The bundled libarchive is built from a pinned source release by `scripts/build-libarchive.sh` with recorded checksums.
   - Updates are deliberate: one dependency per commit, with the upstream change log read and the full test tiers run.
   - Prefer the platform: before proposing a dependency, check whether Foundation, the system frameworks or about 200 lines of our own code solve the problem.
10. **Portable modules.** Modules marked portable use `#if canImport(...)` only at the few seams architecture.md names (FoundationNetworking, swift-crypto, and the `CSQLite` system-library target that gives the journal SQLite3 on Linux) and are built on Linux arm64 with the same language mode and the same warnings policy.

## Alternatives rejected

| Alternative | Reason for rejection |
|---|---|
| Swift 5 language mode with concurrency warnings, migrating later | Migration cost grows with code size, and the engine design (actors per session, cancellation end to end) depends on checked isolation from the start. |
| Main-actor-by-default isolation in all modules | Engine, backend and portable modules do almost no main-actor work; a main-actor default would have to be undone in most of them and would hide accidental main-thread I/O. |
| All code in Xcode targets, no package | `swift test` on Linux would be impossible, and build settings would be scattered over many targets. |
| A thin Xcode project for the app, the XPC service, the askpass tool and the test bundles (the decision of this record until 2026-12-28) | It works, but the sibling apps are SwiftPM-only with a bundle script, and the product owner wants one build setup across the apps. It also kept Sparkle and the test plans outside `swift build` and `swift test`. The cost of leaving it: the bundle layout, resource compilation and signing order are now our script's job, and Xcode's debugger can only attach by name. |
| A package only, with no Xcode project at all | SwiftPM cannot build app extensions, so the two extensions keep a minimal Xcode project from milestone 8. |
| SwiftLint, alone or in addition | It is a further tool to install and configure. swift-format ships with the toolchain and is enough for v1. |
| Warnings as errors in every local build | It blocks experiments and partial work; the CI gate gives the same guarantee for merged code. |
| Version ranges (`from:`) instead of exact pins | A fresh clone could build different code from the same commit; `Package.resolved` alone protects only as long as nobody resolves again. |
| Vendoring dependency sources into the repository | Harder to update and to audit; the one exception is the libarchive build, which SwiftPM cannot build with its compression libraries. |
| Supporting macOS 26 or Intel | Excluded by the product owner; it would add availability checks and a second architecture to every test tier. |
| A deployment target of the newest 27.x | Tests could not run on the hosted `xcode-27` image, which is on macOS 27.0.1. |

## Consequences

- New code must satisfy strict concurrency at once. Wrapping callback interfaces (the low-level XPC interface, `URLSession` delegates, FSEvents) needs care and is concentrated in `EngineClient`, `EngineService`, `HTTPTransport` and `LocalFS`.
- Module boundaries hold only in a build with `--explicit-target-dependency-import-check error`; a plain `swift build` warns and goes on. The flag has no effect on Linux, so the `macos` job of CI enforces the boundaries. It needs a clean full build; a `--target` or incremental build can miss an undeclared import (spike S8).
- Third-party code that is not ready for Swift 6 mode is isolated behind a module boundary. SwiftPM builds dependencies in their own language mode, so their warnings do not fail our build.
- The dependency list stays short, at the price of writing the SFTP codec and the FTP, S3 and WebDAV clients ourselves (ADRs 0005 and 0007 to 0009).
- An ADR is needed even for a small test helper package. This is intended friction.
- The app runs only on macOS 27 or later on Apple silicon.
- Tests that need the assembled app run against the bundle that `scripts/bundle.sh` built: the XPC tier through the executable `EngineProbe`, which is in `Contents/MacOS/` of debug bundles only, under `swift test`, and from milestone 8 the UI smoke tier through the `UISmokeTests` bundle in the extensions' Xcode project (testing.md sections 12 and 13).
- The bundle layout, resource compilation and signing order are the job of `scripts/bundle.sh`, not of Xcode. A mistake there shows only when the assembled app runs, so CI bundles on every push and the XPC tier runs against that bundle.
- Formatting and warnings are checked by commands listed in testing.md section 18; no extra tooling is installed.

## Spikes

- **S8, Linux portability of the portable modules** (testing.md section 20) confirms that Swift 6.4 is installable on `ubuntu-24.04-arm` and that the portable modules build there in Swift 6 language mode with zero warnings. Fallback: the "portable" requirement is kept as a design rule, but Linux builds are dropped from CI.
- **S9, libarchive XCFramework**, confirms that the pinned libarchive build links statically into a Swift 6.4 package target.
- No spike is needed for the remaining points; they are conventions.

## Spike result

- **S13, 2026-12-28: the bundle works.** An app and an XPC service assembled by a script from SwiftPM executables launch, directly and through LaunchServices. `Bundle.module` finds a resource bundle in `Contents/Resources/`. `swift build` compiled the module's String Catalog, so no `xcstringstool` step is needed for modules. The Sparkle framework loads. Tested with a development signature; an ad hoc bundle launches, but the peer requirement refuses it (ADR 0001). Developer ID, notarisation and a launch by XCUITest are open.
- **S9, 2026-12-28: libarchive links statically** into a Swift 6.4 package from an XCFramework that was reproducible on one Mac and Xcode version. `M7-T01` linked it into the real engine; notarisation is open. Details in [ADR 0010](0010-archives-bundled-libarchive.md).

**Spike result (S8, 2026-12-28): the toolchain works on Linux arm64, with one gap.** Swift 6.4.4 in Ubuntu 24.04 containers; no real runner was used. Report: `spikes/S08-linux-portability/RESULT.md`.

- Swift 6.4.4 installs on Ubuntu 24.04 arm64 with swiftly or from the signed tarball ([testing.md](../testing.md) section 19). With swiftly only the toolchain version is pinned: the download of swiftly itself has no version in its address, and its signature was not checked.
- All portable modules build with zero warnings in Swift 6 language mode. Warnings as errors works, and `swift format` is part of the Linux toolchain.
- `--explicit-target-dependency-import-check error` accepts an undeclared import on Linux with the default build system. The deprecated `--build-system native` refuses it.
- swift-nio-ssl 2.39.1 builds there with and without the patch of spike S3, with 60 warnings of its own, and passes its tests with the patch. The fork `crusell/swift-nio-ssl`, branch `session-resumption` ([ADR 0007](0007-ftp-own-client-nio-forked-nio-ssl.md)), was not built on Linux; `M5-T01` checks it.

## Sources

- Xcode 27 includes Swift 6.4, runs only on Apple silicon; arm64-only standard architectures with a macOS 27.0 deployment target (read 2026-12-27): https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes
- Build settings for actor isolation and approachable concurrency: https://developer.apple.com/documentation/xcode/build-settings-reference ; origin in Swift 6.2: https://www.swift.org/blog/swift-6.2-released/
- macOS 27 is Apple silicon only: https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes
- swift-testing, latest tag `swift-6.4.4-RELEASE` (2026-12-16): https://github.com/swiftlang/swift-testing ; feature availability per Swift version: https://github.com/swiftlang/swift-evolution/tree/main/proposals/testing
- Hosted `xcode-27` image on macOS 27.0.1 and the deployment-target issue: https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md , https://github.com/actions/runner-images/issues/15597
- Licences of the v1 dependencies: architecture.md section 3 and the ADRs it links.
- Unverified: the defaults of Xcode 27 app templates for actor isolation and language mode (one blog post and forum snippets only: https://www.donnywals.com/setting-default-actor-isolation-in-xcode-26/ , https://developer.apple.com/forums/thread/818436). This decision sets every relevant build setting explicitly, so it does not depend on the template defaults.
- Unverified, from general knowledge and not in the research notes: the SwiftPM option that fails when `Package.resolved` would change.
