import AppCore
import SwiftUI

/// The bar above the file view while the tab is searched (design-spec.md section 9.1). It follows the search.
struct SearchBar: View {
    let folder: PaneFolder

    var body: some View {
        if let search = folder.tab.search {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(Self.title(for: search.subject, folder: folder.title))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("search.title")
                    if search.text != nil { scopes(search.scope) }
                    Button(String(localized: "search.done", bundle: .module)) { Self.done(folder) }
                        .accessibilityIdentifier("search.done")
                }
                if let note = search.note {
                    Text(Self.text(for: note))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityIdentifier("search.note")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("search.bar")
        }
    }

    private func scopes(_ scope: TabSearch.Scope) -> some View {
        Picker(
            selection: Binding {
                scope
            } set: {
                Self.setScope($0, of: folder)
            }
        ) {
            Text("search.scope.thisFolder", bundle: .module).tag(TabSearch.Scope.thisFolder)
            Text("search.scope.subfolders", bundle: .module).tag(TabSearch.Scope.subfolders)
        } label: {
            Text("search.scope", bundle: .module)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier("search.scope")
    }

    static func title(for subject: TabSearch.Subject, folder: String) -> String {
        switch subject {
        case .name(let text): String(localized: "search.title \(text) \(folder)", bundle: .module)
        case .tag(let tag): String(localized: "search.title.tag \(tag)", bundle: .module)
        }
    }

    static func text(for note: SearchNote) -> String {
        switch note {
        case .incomplete: String(localized: "search.note.incomplete", bundle: .module)
        case .tooMany(let shown): String(localized: "search.note.tooMany \(shown)", bundle: .module)
        }
    }

    static func setScope(_ scope: TabSearch.Scope, of folder: PaneFolder) {
        folder.window.activePane = folder.side
        folder.tab.setSearchScope(scope)
    }

    static func done(_ folder: PaneFolder) {
        folder.window.activePane = folder.side
        folder.tab.endSearch()
        folder.window.onFocusFileView?()
    }
}
