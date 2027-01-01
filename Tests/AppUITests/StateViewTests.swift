import AppKit
import Foundation
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_StateViews {
    private let folder: PaneFolder

    init() throws {
        let files = InMemoryFileSystem(id: .local)
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root)
        let path = try VFSPath.root.appending("folder")
        func pane() -> PaneModel { PaneModel(tab: TabModel(location: Location(fileSystem: .local, path: path))) }
        folder = PaneFolder(window: WindowModel(first: pane(), second: pane()), side: .first, services: services)
    }

    @Test("A state without rows has a view, and one with rows leaves the list alone")
    func contents() {
        let error = VFSError.unsupported(operation: "list")
        #expect(PaneStateView.Content(.loading, in: folder) == .loading)
        #expect(PaneStateView.Content(.emptyFolder, in: folder) == .emptyFolder)
        #expect(PaneStateView.Content(.accessNeeded, in: folder) == .accessNeeded(folder: "folder"))
        #expect(PaneStateView.Content(.error(error), in: folder) == .error(folder: "folder", error))
        #expect(PaneStateView.Content(.notConnected, in: folder) == .notConnected)
        #expect(PaneStateView.Content(.disconnected, in: folder) == .notConnected)
        #expect(PaneStateView.Content(.connecting, in: folder) == .connecting)
        // The banner says these.
        for state in [
            PaneState.content, .loadingMore(count: 1), .refreshing, .reconnecting(attempt: 1), .offline,
            .waitingForService,
        ] {
            #expect(PaneChrome().stateView(for: state, in: folder) == nil)
        }
    }

    @Test("The view lets the pane set its size")
    func size() throws {
        let controller = try #require(PaneChrome().stateView(for: .emptyFolder, in: folder))
        controller.view.setFrameSize(NSSize(width: 50, height: 20))
        controller.view.layoutSubtreeIfNeeded()
        #expect(controller.view.frame.size == NSSize(width: 50, height: 20))
        #expect(controller.view.fittingSize.width <= 50)
    }
}
