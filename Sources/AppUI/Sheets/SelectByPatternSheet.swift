import AppCore
import SwiftUI

/// Select by Pattern… over the window. Apart from the window, as `BatchRenameSheets` is.
struct SelectByPatternSheets: ViewModifier {
    let window: WindowModel

    func body(content: Content) -> some View {
        let binding = Binding<PatternSelection?>(
            get: { window.patternSelection }, set: { if $0 == nil { window.patternSelection?.cancel() } })
        content.sheet(item: binding) { model in SelectByPatternSheet(model: model) }
    }
}

struct SelectByPatternSheet: View {
    @Bindable var model: PatternSelection

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(String(localized: "selectByPattern.title", bundle: .module))
            let label = String(localized: "selectByPattern.pattern", bundle: .module)
            TextField(label, text: $model.pattern, prompt: Text(verbatim: "*.jpg")).textFieldStyle(.roundedBorder)
                .labelsHidden().accessibilityLabel(label)
            Text("selectByPattern.hint", bundle: .module).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                // Nothing is said before there is a pattern.
                if !model.pattern.isEmpty {
                    Text("selectByPattern.matches \(model.count)", bundle: .module).foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button(
                    String(localized: "selectByPattern.cancel", bundle: .module), role: .cancel, action: model.cancel
                )
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "selectByPattern.select", bundle: .module), action: model.select)
                    .keyboardShortcut(.defaultAction).disabled(model.count == 0)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
