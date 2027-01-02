import VFS

/// Search and Filter in Pane as behaviour of a tab. Whoever shows the tab lists what `search` asks for (`PaneFolder`).
extension TabModel {
    // MARK: - Search

    /// Searches by name in the folder and below, or as the active search by name does. Blanks alone end the search, and
    /// the text that is searched for already changes nothing.
    public func search(for text: String) {
        guard !text.allSatisfy(\.isWhitespace) else { return endSearch() }
        guard text != search?.text else { return }
        show(TabSearch(.name(text), scope: search?.scope ?? .subfolders))
    }

    /// Shows the items on all local volumes that have this tag.
    public func showItems(taggedWith tag: String) {
        guard search?.subject != .tag(tag) else { return }
        show(TabSearch(.tag(tag), scope: .subfolders))
    }

    /// Does nothing for a tag.
    public func setSearchScope(_ scope: TabSearch.Scope) {
        guard let search, search.text != nil, search.scope != scope else { return }
        show(TabSearch(search.subject, scope: scope))
    }

    /// Shows the folder again, without a filter. Does nothing without a search.
    public func endSearch() {
        if search != nil { show(nil) }
    }

    /// Goes to the folder. When the tab is there already, it only ends a search: another visit would empty the history of
    /// Forward, the selection and the filter.
    func open(_ location: Location) {
        if self.location != location { navigate(to: location) } else { endSearch() }
    }

    /// Whether the rows are results of a search and not those of the folder.
    var showsResults: Bool { search?.showsResults == true }

    private func show(_ next: TabSearch?) {
        var next = next
        next?.pathWidth = search?.pathWidth
        let showsResults = next?.showsResults == true
        // Results are local items, whose paths mean nothing on a server or in an archive.
        guard !showsResults || location.fileSystem == .local else { return }
        if showsResults || self.showsResults {
            let folder = current
            // Observers are called at each change, so the old rows have to be gone before anything else changes.
            beginVisit()
            if showsResults { next?.folder = folder }
            search = next
            // The columns, which come back with the selection, take the scroll position over.
            scrollAnchor = showsResults ? nil : folder.scrollAnchor
            selection = showsResults ? Selection() : folder.selection
        } else {
            search = next
        }
        filter = showsResults ? nil : next?.text
    }

    // MARK: - Filter in Pane

    /// Whether there is a filter besides the search. In This Folder the filter is the search itself.
    package var hasOpenFilter: Bool { filter != nil && search?.scope != .thisFolder }

    /// Opens the filter. A search in This Folder goes on as one, with its text.
    func openFilter() {
        if search?.scope == .thisFolder { search = nil }
        if filter == nil { filter = "" }
    }

    // MARK: - Esc

    var canCancel: Bool { hasOpenFilter || search != nil || canCancelLoading }

    /// One step back: from the filter, else from the search, else from a folder that is still being read.
    func cancel() {
        if hasOpenFilter {
            filter = nil
        } else if search != nil {
            endSearch()
        } else {
            cancelLoading()
        }
    }

    // MARK: - Rows

    /// The only way from a row to its item: the real path of a result, else the name in the folder. nil for a name that
    /// no path can hold.
    package func path(of entry: Entry) -> VFSPath? {
        location.path.item(entry.name, isResult: showsResults)
    }

    /// Results come from many folders, so they are a list with a Path column whatever `viewMode` is.
    public var shownViewMode: ViewMode { showsResults ? .list : viewMode }

    /// `columns`, and Path after Name while results show. Setting it stores everything but Path in `columns`; the width
    /// of Path lasts as long as the search.
    public var shownColumns: [ColumnSpec] {
        get {
            guard let search, search.showsResults else { return columns }
            var columns = columns
            let name = columns.firstIndex { $0.field == .name }
            columns.insert(ColumnSpec(.path, width: search.pathWidth), at: name.map { $0 + 1 } ?? 0)
            return columns
        }
        set {
            if let path = newValue.first(where: { $0.field == .path }) { search?.pathWidth = path.width }
            columns = newValue.filter { $0.field != .path }
        }
    }
}

extension VFSPath {
    /// The item that a row of this folder stands for, or a row of results that are shown in its place. A file name in a
    /// folder is never taken for the path of a result.
    package func item(_ name: FileName, isResult: Bool) -> VFSPath? {
        isResult ? name.resultPath : try? appending(name)
    }
}
