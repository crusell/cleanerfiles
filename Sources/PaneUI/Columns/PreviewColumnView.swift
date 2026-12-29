import AppCore
import AppKit
import LocalFS
import QuickLookThumbnailing
import VFS

/// The last column when one file is selected: its picture, name, kind, size and dates (design-spec.md section 9.1). Of a
/// file on a server it shows the icon of its type.
@MainActor
final class PreviewColumnView: NSView {
    private static let pictureSize: CGFloat = 150
    /// Files that an arrow key passes faster than this get no thumbnail.
    private static let pause = Duration.milliseconds(100)

    let picture = NSImageView()
    let name = NSTextField(wrappingLabelWithString: "")
    let details = NSTextField(wrappingLabelWithString: "")
    private let text = ListText()
    private var kinds = KindText()
    private let icons = TypeIcons()
    private var shown: (entry: Entry, location: Location)?
    private var loading: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        name.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        name.maximumNumberOfLines = 3
        name.lineBreakMode = .byCharWrapping
        details.font = .preferredFont(forTextStyle: .callout)
        details.textColor = .secondaryLabelColor
        for label in [name, details] { label.alignment = .center }
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("pane.preview")

        let stack = NSStackView(views: [picture, name, details])
        stack.orientation = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let width = picture.widthAnchor.constraint(equalToConstant: Self.pictureSize)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            width, picture.heightAnchor.constraint(equalToConstant: Self.pictureSize),
        ])
        for label in [name, details] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    isolated deinit { loading?.cancel() }

    func show(_ entry: Entry?, in location: Location) {
        if let entry, let shown, shown == (entry, location) { return }
        loading?.cancel()
        shown = entry.map { ($0, location) }
        guard let entry else { return }
        name.stringValue = entry.name.display
        details.stringValue = lines(for: entry).joined(separator: "\n")
        picture.image = icons.icon(for: kinds.type(for: entry))
        guard location.fileSystem == .local, let path = try? location.path.appending(entry.name),
            let url = fileURL(path)
        else { return }
        loading = Task { [weak self, scale = window?.backingScaleFactor ?? 1] in
            try? await Task.sleep(for: Self.pause)
            guard !Task.isCancelled else { return }
            let request = QLThumbnailGenerator.Request(
                fileAt: url, size: CGSize(width: Self.pictureSize, height: Self.pictureSize), scale: scale,
                representationTypes: .thumbnail)
            let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            if !Task.isCancelled, let thumbnail { self?.picture.image = thumbnail.nsImage }
        }
    }

    private func lines(for entry: Entry) -> [String] {
        var lines = [kinds.text(for: entry)]
        if entry.size != nil { lines[0] += " · " + text.text(for: .size, of: entry) }
        if entry.modified != nil {
            let date = text.text(for: .modified, of: entry)
            lines.append(String(localized: "pane.preview.modified", defaultValue: "Modified: \(date)", bundle: .module))
        }
        if entry.created != nil {
            let date = text.text(for: .created, of: entry)
            lines.append(String(localized: "pane.preview.created", defaultValue: "Created: \(date)", bundle: .module))
        }
        return lines
    }
}
