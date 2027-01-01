import AppCore
import AppKit
import EngineProtocol
import UniformTypeIdentifiers
import VFS

/// What the Quick Look panel shows over its content while an item of a server has no local file (design-spec.md section
/// 17): that it is fetched, why it is not, or the folder when nothing is selected.
@MainActor
final class PreviewPlaceholderView: NSView {
    struct Content: Equatable {
        /// The button, which Return presses too.
        enum Action: Equatable { case download, tryAgain, reconnect, cancel }

        var type: UTType
        var title: String
        var lines: [String] = []
        /// Of a download that runs; `.some(nil)` while its size is not known.
        var fraction: Double??
        var action: Action?
    }

    let picture = NSImageView()
    let title = NSTextField(wrappingLabelWithString: "")
    let details = NSTextField(wrappingLabelWithString: "")
    let bar = NSProgressIndicator()
    let button = NSButton()
    private let icons = TypeIcons()
    private let onAction: (Content.Action) -> Void

    /// nil: nothing is covered.
    var content: Content? {
        didSet { if content != oldValue { update() } }
    }

    init(onAction: @escaping (Content.Action) -> Void) {
        self.onAction = onAction
        super.init(frame: .zero)
        isHidden = true
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityElement(false)
        title.font = .preferredFont(forTextStyle: .title3)
        title.maximumNumberOfLines = 3
        title.lineBreakMode = .byCharWrapping
        details.textColor = .secondaryLabelColor
        for label in [title, details] {
            label.alignment = .center
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 1
        button.bezelStyle = .push
        button.target = self
        button.action = #selector(press)
        setAccessibilityIdentifier("quickLook.placeholder")

        let stack = NSStackView(views: [picture, title, details, bar, button])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            picture.widthAnchor.constraint(equalToConstant: 64),
            picture.heightAnchor.constraint(equalToConstant: 64),
            bar.widthAnchor.constraint(equalToConstant: 240),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// The view of the panel below it must not show through.
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
    }

    @objc private func press() {
        if let action = content?.action { onAction(action) }
    }

    private func update() {
        isHidden = content == nil
        guard let content else { return }
        picture.image = icons.icon(for: content.type)
        title.stringValue = content.title
        details.stringValue = content.lines.joined(separator: "\n")
        details.isHidden = content.lines.isEmpty
        bar.isHidden = content.fraction == nil
        if let fraction = content.fraction {
            bar.isIndeterminate = fraction == nil
            if let fraction { bar.doubleValue = fraction } else { bar.startAnimation(nil) }
        }
        button.isHidden = content.action == nil
        button.title =
            switch content.action {
            case .download:
                String(
                    localized: "quickLook.button.download", defaultValue: "Download and Preview", bundle: .module)
            case .tryAgain: String(localized: "quickLook.button.tryAgain", defaultValue: "Try Again", bundle: .module)
            case .reconnect: String(localized: "quickLook.button.reconnect", defaultValue: "Reconnect", bundle: .module)
            case .cancel: String(localized: "quickLook.button.cancel", defaultValue: "Cancel", bundle: .module)
            case nil: ""
            }
    }
}

/// Makes the texts of the placeholder.
@MainActor
struct PreviewTexts {
    private var kinds = KindText()
    private let text = ListText()

    /// For the folder, when nothing is selected.
    func content(ofFolder name: String, itemCount: Int, _ host: String) -> PreviewPlaceholderView.Content {
        let count = String(localized: "pane.status.items", defaultValue: "\(itemCount) items", bundle: .module)
        return PreviewPlaceholderView.Content(type: .folder, title: name, lines: [count + " · " + Self.on(host)])
    }

    /// nil when there is nothing to cover: the file is here.
    mutating func content(
        _ state: QuickLookCache.State, of entry: Entry, _ host: String
    ) -> PreviewPlaceholderView.Content? {
        var content = PreviewPlaceholderView.Content(type: kinds.type(for: entry), title: entry.name.display)
        switch state {
        case .ready: return nil
        case .waiting: break
        case .none: content.lines = [facts(of: entry, host)]
        case .loading(let progress):
            content.lines = [
                String(
                    localized: "quickLook.fetching", defaultValue: "Fetching preview from \(host)…", bundle: .module)
            ]
            if let progress, progress.bytesTotal > 0 {
                let (done, total) = (bytes(progress.bytesDone), bytes(progress.bytesTotal))
                content.lines.append(
                    String(
                        localized: "quickLook.progress", defaultValue: "\(done) of \(total)", bundle: .module))
                content.fraction = min(Double(progress.bytesDone) / Double(progress.bytesTotal), 1)
            } else {
                content.fraction = .some(nil)
            }
            content.action = .cancel
        case .notFetched:
            content.lines = [
                facts(of: entry, host),
                String(
                    localized: "quickLook.wholeFile", defaultValue: "Previewing downloads the whole file.",
                    bundle: .module),
            ]
            content.action = .download
        case .failed(let error):
            content.title = Self.unavailable
            content.lines = [entry.name.display] + [error.transferReason].compactMap(\.self)
            content.action = .tryAgain
        case .offline:
            content.title = Self.unavailable
            content.lines = [
                String(
                    localized: "quickLook.offline",
                    defaultValue: "\(host) is offline. The file’s details are shown from the last listing.",
                    bundle: .module),
                facts(of: entry, host),
            ]
            if entry.modified != nil {
                let date = text.text(for: .modified, of: entry)
                content.lines.append(
                    String(localized: "pane.preview.modified", defaultValue: "Modified: \(date)", bundle: .module))
            }
            content.action = .reconnect
        }
        return content
    }

    private static var unavailable: String {
        String(localized: "quickLook.unavailable", defaultValue: "Preview Unavailable", bundle: .module)
    }

    private static func on(_ host: String) -> String {
        String(localized: "quickLook.onServer", defaultValue: "on \(host)", bundle: .module)
    }

    /// "Gzip archive · 1.4 GB · on web01". Without the size of a folder or a link, which says nothing of the file.
    private mutating func facts(of entry: Entry, _ host: String) -> String {
        let size = entry.kind == .file ? entry.size.map(bytes) : nil
        return [kinds.text(for: entry), size, Self.on(host)].compactMap(\.self).joined(separator: " · ")
    }

    private func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(ByteCountFormatStyle(style: .file))
    }
}
