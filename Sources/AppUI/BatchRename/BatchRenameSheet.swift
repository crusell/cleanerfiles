import AppCore
import PaneUI
import SwiftUI
import VFS

/// Rename Items… over the window (design-spec.md section 14). Apart from the window, as `TransferListSheets` is.
struct BatchRenameSheets: ViewModifier {
    let window: WindowModel

    func body(content: Content) -> some View {
        let binding = Binding<BatchRenameModel?>(
            get: { window.batchRename }, set: { if $0 == nil { window.batchRename?.close() } })
        content.sheet(item: binding) { model in BatchRenameSheet(model: model) }
    }
}

struct BatchRenameSheet: View {
    let model: BatchRenameModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                SheetHeading(BatchRenameTexts.title(model.names.count))
                Text(verbatim: BatchRenameTexts.subtitle(model.folder)).foregroundStyle(.secondary).lineLimit(1)
                    .truncationMode(.head)
            }
            RuleList(model: model)
            Text("batchRename.preview", bundle: .module).font(.subheadline.weight(.semibold))
            PreviewTable(model: model)
            Footer(model: model)
        }
        .padding(20)
        .frame(width: 720, height: 600)
        .disabled(model.phase == .submitting)
    }
}

// MARK: - Rules

private struct RuleList: View {
    let model: BatchRenameModel

    var body: some View {
        List {
            ForEach(Array(model.rules.enumerated()), id: \.offset) { index, rule in
                RuleRow(model: model, index: index, rule: rule)
            }
            .onMove { from, to in
                guard let source = from.first else { return }
                model.moveRule(from: source, to: source < to ? to - 1 : to)
            }
        }
        .listStyle(.bordered)
        .frame(height: min(CGFloat(model.rules.count) * 44 + 8, 180))
        .disabled(model.phase != .editing)
    }
}

private struct RuleRow: View {
    let model: BatchRenameModel
    let index: Int
    let rule: RenameRule

    private var binding: Binding<RenameRule> {
        Binding(
            get: { model.rules.indices.contains(index) ? model.rules[index] : rule },
            set: { if model.rules.indices.contains(index) { model.rules[index] = $0 } })
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                .accessibilityLabel(BatchRenameTexts.text("batchRename.rule.move"))
            Picker(
                BatchRenameTexts.text("batchRename.rule.type"),
                selection: Binding(get: { rule.kind }, set: { binding.wrappedValue = $0.empty })
            ) {
                ForEach(RenameRule.Kind.allCases, id: \.self) { Text(verbatim: BatchRenameTexts.kind($0.empty)) }
            }
            .labelsHidden().fixedSize()
            RuleFields(rule: binding, problem: model.ruleProblems[index])
            Spacer(minLength: 0)
            Button {
                model.removeRule(at: index)
            } label: {
                Image(systemName: "minus")
            }
            .accessibilityLabel(BatchRenameTexts.text("batchRename.rule.remove"))
            Button {
                model.addRule(.replaceText(.init()), after: index)
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel(BatchRenameTexts.text("batchRename.rule.add"))
        }
        .controlSize(.small)
    }
}

/// The fields of one rule type.
private struct RuleFields: View {
    @Binding var rule: RenameRule
    let problem: RenameRule.Problem?

    var body: some View {
        switch rule {
        case .replaceText(let replace): replaceFields(replace)
        case .addText(let add):
            field("batchRename.field.text", add.text) { text in update(add, RenameRule.addText) { $0.text = text } }
            menu(RenameRule.AddText.Side.allCases, add.side, BatchRenameTexts.side) { side in
                update(add, RenameRule.addText) { $0.side = side }
            }
        case .number(let number): numberFields(number)
        case .changeCase(let change):
            menu(RenameRule.ChangeCase.Style.allCases, change.style, BatchRenameTexts.style) { style in
                update(change, RenameRule.changeCase) { $0.style = style }
            }
            menu(RenameRule.ChangeCase.Part.allCases, change.part, BatchRenameTexts.part) { part in
                update(change, RenameRule.changeCase) { $0.part = part }
            }
        case .date(let date):
            menu(RenameRule.InsertDate.Source.allCases, date.source, BatchRenameTexts.source) { source in
                update(date, RenameRule.date) { $0.source = source }
            }
            field("batchRename.field.format", date.format) { format in
                update(date, RenameRule.date) { $0.format = format }
            }
            menu(RenameRule.Position.allCases, date.position, BatchRenameTexts.position) { position in
                update(date, RenameRule.date) { $0.position = position }
            }
        case .removeCharacters(let remove):
            menu(RenameRule.RemoveCharacters.Side.allCases, remove.side, BatchRenameTexts.removeSide) { side in
                update(remove, RenameRule.removeCharacters) { $0.side = side }
            }
            count("batchRename.field.count", remove.count, in: 0...255) { count in
                update(remove, RenameRule.removeCharacters) { $0.count = count }
            }
        }
    }

    /// Sets the rule to `value` changed by `change`.
    private func update<Value>(_ value: Value, _ wrap: (Value) -> RenameRule, _ change: (inout Value) -> Void) {
        var value = value
        change(&value)
        rule = wrap(value)
    }

    @ViewBuilder private func replaceFields(_ replace: RenameRule.ReplaceText) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            field("batchRename.field.find", replace.find) { find in
                update(replace, RenameRule.replaceText) { $0.find = find }
            }
            .overlay(alignment: .bottom) {
                if problem != nil { Rectangle().fill(.red).frame(height: 1) }
            }
            if let problem {
                Text(verbatim: BatchRenameTexts.ruleProblem(problem)).font(.caption).foregroundStyle(.red)
            }
        }
        field("batchRename.field.replacement", replace.replacement) { replacement in
            update(replace, RenameRule.replaceText) { $0.replacement = replacement }
        }
        Toggle(
            BatchRenameTexts.text("batchRename.field.regex"),
            isOn: Binding(
                get: { replace.isRegularExpression },
                set: { isOn in update(replace, RenameRule.replaceText) { $0.isRegularExpression = isOn } }))
        Menu {
            Toggle(
                BatchRenameTexts.text("batchRename.field.caseSensitive"),
                isOn: Binding(
                    get: { replace.isCaseSensitive },
                    set: { isOn in update(replace, RenameRule.replaceText) { $0.isCaseSensitive = isOn } }))
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(BatchRenameTexts.text("batchRename.rule.options"))
    }

    @ViewBuilder private func numberFields(_ number: RenameRule.Number) -> some View {
        count("batchRename.field.start", number.start, in: 0...999_999) { start in
            update(number, RenameRule.number) { $0.start = start }
        }
        count("batchRename.field.digits", number.digits, in: 1...9) { digits in
            update(number, RenameRule.number) { $0.digits = digits }
        }
        menu(RenameRule.Position.allCases, number.position, BatchRenameTexts.position) { position in
            update(number, RenameRule.number) { $0.position = position }
        }
        field("batchRename.field.separator", number.separator) { separator in
            update(number, RenameRule.number) { $0.separator = separator }
        }
        .frame(width: 60)
    }

    private func field(
        _ key: String.LocalizationValue, _ value: String, set: @escaping (String) -> Void
    ) -> some View {
        let label = BatchRenameTexts.text(key)
        return TextField(label, text: Binding(get: { value }, set: { set($0) }), prompt: Text(verbatim: label))
            .textFieldStyle(.roundedBorder).frame(minWidth: 80)
    }

    private func count(
        _ key: String.LocalizationValue, _ value: Int, in range: ClosedRange<Int>, set: @escaping (Int) -> Void
    ) -> some View {
        let label = BatchRenameTexts.text(key)
        return HStack(spacing: 4) {
            Text(verbatim: label).foregroundStyle(.secondary)
            TextField(
                label, value: Binding(get: { value }, set: { set(min(max($0, range.lowerBound), range.upperBound)) }),
                format: .number.grouping(.never)
            )
            .textFieldStyle(.roundedBorder).frame(width: 56).labelsHidden()
        }
    }

    private func menu<Value: Hashable>(
        _ values: [Value], _ value: Value, _ title: @escaping (Value) -> String, set: @escaping (Value) -> Void
    ) -> some View {
        Picker(selection: Binding(get: { value }, set: { set($0) })) {
            ForEach(values, id: \.self) { Text(verbatim: title($0)) }
        } label: {
            EmptyView()
        }
        .labelsHidden().fixedSize()
    }
}

// MARK: - Preview

private struct PreviewTable: View {
    let model: BatchRenameModel

    var body: some View {
        // The rows go to the table as they are: only the cells it shows look up their outcomes.
        Table(model.preview.rows) {
            TableColumn(BatchRenameTexts.text("batchRename.column.current")) { row in
                Text(verbatim: VisibleName.isolated(row.oldName.display)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(row.isUnchanged ? .secondary : .primary)
            }
            TableColumn(BatchRenameTexts.text("batchRename.column.new")) { row in
                Text(verbatim: VisibleName.isolated(row.newName)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(isBad(row) ? Color.red : row.isUnchanged ? .secondary : .primary)
            }
            TableColumn(BatchRenameTexts.text("batchRename.column.note")) { row in
                if let note = BatchRenameTexts.note(row, model.outcomes[row.oldName]) {
                    Text(verbatim: note).lineLimit(1).help(note)
                        .foregroundStyle(isBad(row) ? Color.red : .secondary)
                }
            }
        }
        .frame(minHeight: 200)
    }

    private func isBad(_ row: BatchRenameRow) -> Bool {
        row.problem != nil || model.outcomes[row.oldName]?.isFailed == true
    }
}

// MARK: - Footer

private struct Footer: View {
    let model: BatchRenameModel

    var body: some View {
        HStack(spacing: 8) {
            status
            Spacer()
            switch model.phase {
            case .renaming:
                if let progress = model.progress {
                    ProgressView().controlSize(.small)
                    Text(verbatim: BatchRenameTexts.renaming(progress.done, of: progress.total))
                        .foregroundStyle(.secondary)
                }
                Button(BatchRenameTexts.text("batchRename.stop"), action: model.stop).keyboardShortcut(.cancelAction)
            case .ended:
                Button(BatchRenameTexts.text("batchRename.close"), role: .cancel, action: model.close)
                    .keyboardShortcut(.cancelAction)
                if model.failedCount > 0 {
                    Button(BatchRenameTexts.retry(model.failedCount), action: model.retryFailed)
                        .keyboardShortcut(.defaultAction)
                }
            case .editing, .submitting:
                Button(BatchRenameTexts.text("batchRename.cancel"), role: .cancel, action: model.close)
                    .keyboardShortcut(.cancelAction)
                Button(BatchRenameTexts.apply(model.preview.changedCount), action: model.apply)
                    .keyboardShortcut(.defaultAction).disabled(!model.canApply)
            }
        }
    }

    @ViewBuilder private var status: some View {
        let status = model.status
        if let text = BatchRenameTexts.problem(status) {
            Label {
                Text(verbatim: text)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        } else if status == .ready {
            Label {
                Text(verbatim: BatchRenameTexts.noConflicts(isUndoable: model.isUndoable))
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        } else if status == .nothingChanges {
            Text("batchRename.hint", bundle: .module).foregroundStyle(.secondary)
        }
    }
}
