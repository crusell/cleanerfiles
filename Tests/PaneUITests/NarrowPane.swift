import AppCore
import AppKit
import InMemoryFS
import Testing
import VFS

@testable import PaneUI

/// A pane that is as narrow as a pane can be, on a file system with `capabilities`.
@MainActor final class NarrowPane {
    static let width: CGFloat = 280
    let chrome: any PaneChromeProvider
    let model: WindowModel
    let folder: PaneFolder
    let controller: PaneViewController
    let window: OffscreenWindow

    init(
        chrome: any PaneChromeProvider = NoChrome(), capabilities: Capabilities = .inMemoryDefault,
        at path: VFSPath = .root
    ) {
        self.chrome = chrome
        let files = InMemoryFileSystem(id: .local, capabilities: capabilities)
        func tab() -> TabModel { TabModel(location: Location(fileSystem: .local, path: path)) }
        model = WindowModel(first: PaneModel(tab: tab()), second: PaneModel(tab: tab()))
        folder = PaneFolder(window: model, side: .first, services: quietServices(files))
        controller = PaneViewController(folder: folder, chrome: chrome)
        window = OffscreenWindow(showing: controller, size: NSSize(width: Self.width, height: 400))
    }

    var bar: PathBarViewController { controller.pathBar }

    /// The whole indicator can be seen, at the trailing edge, and the path and the field end before it.
    func expectShown(_ indicator: PathIndicatorView, text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        window.update()
        let frame = indicator.frame(in: bar.view)
        #expect(!indicator.isHiddenOrHasHiddenAncestor, sourceLocation: sourceLocation)
        #expect(bar.view.bounds.width == Self.width && bar.view.bounds.contains(frame), sourceLocation: sourceLocation)
        #expect(frame.maxX == Self.width - 8, sourceLocation: sourceLocation)
        #expect(indicator.label.stringValue == text, sourceLocation: sourceLocation)
        #expect(
            indicator.label.frame.width >= indicator.label.intrinsicContentSize.width, sourceLocation: sourceLocation)
        #expect(indicator.symbol.image != nil && indicator.symbol.frame.width > 0, sourceLocation: sourceLocation)
        for control in [bar.pathControl, bar.field] {
            #expect(control.frame.width > 0 && control.frame.maxX < frame.minX, sourceLocation: sourceLocation)
        }
    }
}

extension NSView {
    /// This view's frame in the coordinates of `view`.
    func frame(in view: NSView) -> NSRect { convert(bounds, to: view) }
}
