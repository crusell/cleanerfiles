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

private enum RuleKind: CaseIterable, Hashable {
    case replaceText, addText, number, changeCase, date, removeCharacters

    init(_ rule: RenameRule) {
        switch rule {
        case .replaceText: self = .replaceText
        case .addText: self = .addText
        case .number: self = .number
        case .changeCase: self = .changeCase
        case .date: self = .date
        case .removeCharacters: self = .removeCharacters
        }
    }

    var empty: RenameRule {
        switch self {
        case .replaceText: .replaceText(.init())
        case .addText: .addText(.init())
        case .number: .number(.init())
        case .changeCase: .changeCase(.init())
        case .date: .date(.init())
        case .removeCharacters: .removeCharacters(.init())
        }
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
                selection: Binding(get: { RuleKind(rule) }, set: { binding.wrappedValue = $0.empty })
            ) {
                ForEach(RuleKind.allCases, id: \.self) { Text(verbatim: BatchRenameTexts.kind($0.empty)) }
            }
            .labelsHidden().fixedSize()
            RuleFields(rule: binding, problem: model.preview.ruleProblems[index])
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
            field("batchRename.field.text", add.text) { rule = .addText(.init(text: $0, side: add.side)) }
            menu(RenameRule.AddText.Side.allCases, add.side, BatchRenameTexts.side) {
                rule = .addText(.init(text: add.text, side: $0))
            }
        case .number(let number): numberFields(number)
        case .changeCase(let change):
            menu(RenameRule.ChangeCase.Style.allCases, change.style, BatchRenameTexts.style) {
                rule = .changeCase(.init(style: $0, part: change.part))
            }
            menu(RenameRule.ChangeCase.Part.allCases, change.part, BatchRenameTexts.part) {
                rule = .changeCase(.init(style: change.style, part: $0))
            }
        case .date(let date):
            menu(RenameRule.InsertDate.Source.allCases, date.source, BatchRenameTexts.source) {
                rule = .date(.init(source: $0, format: date.format, position: date.position))
            }
            field("batchRename.field.format", date.format) {
                rule = .date(.init(source: date.source, format: $0, position: date.position))
            }
            menu(RenameRule.Position.allCases, date.position, BatchRenameTexts.position) {
                rule = .date(.init(source: date.source, format: date.format, position: $0))
            }
        case .removeCharacters(let remove):
            menu(RenameRule.RemoveCharacters.Side.allCases, remove.side, BatchRenameTexts.removeSide) {
                rule = .removeCharacters(.init(side: $0, count: remove.count))
            }
            count("batchRename.field.count", remove.count, in: 0...255) {
                rule = .removeCharacters(.init(side: remove.side, count: $0))
            }
        }
    }

    @ViewBuilder private func replaceFields(_ replace: RenameRule.ReplaceText) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            field("batchRename.field.find", replace.find) {
                var new = replace
                new.find = $0
                rule = .replaceText(new)
            }
            .overlay(alignment: .bottom) {
                if problem != nil { Rectangle().fill(.red).frame(height: 1) }
            }
            if let problem {
                Text(verbatim: BatchRenameTexts.ruleProblem(problem)).font(.caption).foregroundStyle(.red)
            }
        }
        field("batchRename.field.replacement", replace.replacement) {
            var new = replace
            new.replacement = $0
            rule = .replaceText(new)
        }
        Toggle(
            BatchRenameTexts.text("batchRename.field.regex"),
            isOn: Binding(
                get: { replace.isRegularExpression },
                set: {
                    var new = replace
                    new.isRegularExpression = $0
                    rule = .replaceText(new)
                }))
        Menu {
            Toggle(
                BatchRenameTexts.text("batchRename.field.caseSensitive"),
                isOn: Binding(
                    get: { replace.isCaseSensitive },
                    set: {
                        var new = replace
                        new.isCaseSensitive = $0
                        rule = .replaceText(new)
                    }))
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(BatchRenameTexts.text("batchRename.rule.options"))
    }

    @ViewBuilder private func numberFields(_ number: RenameRule.Number) -> some View {
        count("batchRename.field.start", number.start, in: 0...999_999) {
            rule = .number(
                .init(start: $0, digits: number.digits, position: number.position, separator: number.separator))
        }
        count("batchRename.field.digits", number.digits, in: 1...9) {
            rule = .number(
                .init(start: number.start, digits: $0, position: number.position, separator: number.separator))
        }
        menu(RenameRule.Position.allCases, number.position, BatchRenameTexts.position) {
            rule = .number(.init(start: number.start, digits: number.digits, position: $0, separator: number.separator))
        }
        field("batchRename.field.separator", number.separator) {
            rule = .number(.init(start: number.start, digits: number.digits, position: number.position, separator: $0))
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

private struct PreviewRow: Identifiable {
    let id: Int
    let row: BatchRenameRow
    let outcome: BatchRenameModel.Outcome?
}

private struct PreviewTable: View {
    let model: BatchRenameModel

    private var rows: [PreviewRow] {
        model.preview.rows.enumerated().map { PreviewRow(id: $0, row: $1, outcome: model.outcomes[$1.oldName]) }
    }

    var body: some View {
        Table(rows) {
            TableColumn(BatchRenameTexts.text("batchRename.column.current")) { item in
                Text(verbatim: VisibleName.isolated(item.row.oldName.display)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(item.row.isUnchanged ? .secondary : .primary)
            }
            TableColumn(BatchRenameTexts.text("batchRename.column.new")) { item in
                Text(verbatim: VisibleName.isolated(item.row.newName)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(
                        item.row.problem != nil || isFailed(item.outcome)
                            ? Color.red : item.row.isUnchanged ? .secondary : .primary)
            }
            TableColumn(BatchRenameTexts.text("batchRename.column.note")) { item in
                if let note = BatchRenameTexts.note(item.row, item.outcome) {
                    Text(verbatim: note).lineLimit(1).help(note)
                        .foregroundStyle(item.row.problem != nil || isFailed(item.outcome) ? Color.red : .secondary)
                }
            }
        }
        .frame(minHeight: 200)
    }

    private func isFailed(_ outcome: BatchRenameModel.Outcome?) -> Bool {
        if case .failed = outcome { true } else { false }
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
        if let text = BatchRenameTexts.problem(in: model) {
            Label {
                Text(verbatim: text)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        } else if model.phase == .editing, model.preview.canApply {
            Label {
                Text(verbatim: BatchRenameTexts.noConflicts(isUndoable: model.isUndoable))
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        } else if model.phase == .editing, model.preview.isComplete, model.preview.changedCount == 0 {
            Text("batchRename.hint", bundle: .module).foregroundStyle(.secondary)
        }
    }
}
