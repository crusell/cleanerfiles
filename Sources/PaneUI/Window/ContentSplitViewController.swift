import AppCore
import AppKit

/// The content of a main window: the pane area, with room for the bottom panel below it (ui.md section 1.3).
public final class ContentSplitViewController: NSSplitViewController {
    private let window: MainWindow
    let paneArea: PaneAreaViewController

    public init(window: MainWindow, chrome: any PaneChromeProvider) {
        self.window = window
        paneArea = PaneAreaViewController(
            model: window.model, folders: [window.folders.first, window.folders.second], chrome: chrome)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// The width that the visible panes need, with the divider between them.
    public static func minimumWidth(for layout: PaneLayout) -> CGFloat {
        let pane = PaneAreaViewController.minimumWidth
        return layout == .sideBySide ? 2 * pane + 1 : pane
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = false
        splitView.dividerStyle = .thin
        addSplitViewItem(NSSplitViewItem(viewController: paneArea))
        window.model.onCloseRequest = { [weak self] in self?.view.window?.performClose(nil) }
        window.model.onFocusFileView = { [weak self] in self?.paneArea.focusActivePane() }
        window.model.onGoToFolder = { [weak self] in self?.paneArea.goToFolder() }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        // Not when a view already has the focus.
        if let window = view.window, window.firstResponder === window { paneArea.focusActivePane() }
    }
}
