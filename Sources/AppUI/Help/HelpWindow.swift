import AppCore
import SwiftUI

/// The Help window (ui.md section 9.12): the topics with a search field, and the chosen topic.
struct HelpWindow: View {
    static let sceneID = "help"

    @Bindable var model: HelpModel

    var body: some View {
        let results = model.results
        NavigationSplitView {
            List(results, selection: $model.selection) { Text($0.title) }
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
                .overlay {
                    if results.isEmpty { ContentUnavailableView.search(text: model.query) }
                }
                .searchable(text: $model.query, placement: .sidebar)
        } detail: {
            if let topic = model.topic {
                // A new identity starts at the top.
                HelpTopicView(topic: topic).id(topic.id)
            }
        }
        .frame(minWidth: 560, minHeight: 320)
    }
}

struct HelpTopicView: View {
    let topic: HelpTopic

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(topic.title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                ForEach(topic.blocks.indices, id: \.self) { view(of: topic.blocks[$0]) }
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder private func view(of block: HelpTopic.Block) -> some View {
        switch block {
        case .heading(let text): Text(text).font(.title2.bold()).padding(.top, 10).accessibilityAddTraits(.isHeader)
        case .paragraph(let text): Text(text)
        case .item(let number, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: number.map { "\($0)." } ?? "•").frame(minWidth: 16, alignment: .trailing)
                Text(text)
            }
            .accessibilityElement(children: .combine)
        case .shortcut(let command, let keys):
            HStack(alignment: .firstTextBaseline) {
                Text(command)
                Spacer()
                Text(keys.joined(separator: ", ")).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
