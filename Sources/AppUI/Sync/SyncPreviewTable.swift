import AppCore
import EngineProtocol
import PaneUI
import SwiftUI
import VFS

/// The table of the preview step (design-spec.md section 13.2). It is an `NSTableView`: a SwiftUI `Table` missed the
/// time limit with 10,000 rows (ui.md section 14, D3).
struct SyncPreviewTable: View {
    private let preview: SyncPreview
    private let spec: SyncSpec
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    init(preview: SyncPreview, spec: SyncSpec) {
        self.preview = preview
        self.spec = spec
    }

    var body: some View {
        Representable(preview: preview, spec: spec, locale: locale, timeZone: timeZone)
            // A new comparison has a table of its own.
            .id(ObjectIdentifier(preview))
    }

    private struct Representable: NSViewControllerRepresentable {
        let preview: SyncPreview
        let spec: SyncSpec
        let locale: Locale
        let timeZone: TimeZone

        func makeNSViewController(context: Context) -> SyncPreviewTableController {
            let locale = locale
            let timeZone = timeZone
            let rows = SyncPreviewRows(preview: preview, locale: locale) { $0.formatted(locale, timeZone) }
            return SyncPreviewTableController(
                rows: rows, left: spec.left.path.components.last?.display ?? "/",
                right: spec.right.path.components.last?.display ?? "/")
        }

        func updateNSViewController(_ controller: SyncPreviewTableController, context: Context) {}
    }
}
