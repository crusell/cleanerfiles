import VFS

/// What is searched for (`local-files.md` section 8).
package struct SearchRequest: Equatable, Sendable {
    package enum Subject: Equatable, Sendable {
        /// The folder and everything below it.
        case name(String, below: VFSPath)
        /// All indexed local volumes.
        case tag(String)
    }

    package let subject: Subject
    package let includesHidden: Bool

    package init(_ subject: Subject, includesHidden: Bool) {
        self.subject = subject
        self.includesHidden = includesHidden
    }
}

/// Why a search shows less than there is. The text belongs to whoever shows it.
public enum SearchNote: Equatable, Sendable {
    /// "Search incomplete"
    case incomplete
    /// The cap on results.
    case tooMany(shown: Int)
}

package struct SearchLimits: Sendable {
    package var results: Int
    /// How many entries the enumeration examines.
    package var entries: Int
    /// How long the index may gather, and how long the enumeration may take after it.
    package var duration: Duration
    /// How long the index may take to deliver its first path.
    package var gathering: Duration

    package init(
        results: Int = 10_000, entries: Int = 200_000, duration: Duration = .seconds(10),
        gathering: Duration = .seconds(2)
    ) {
        self.results = results
        self.entries = entries
        self.duration = duration
        self.gathering = gathering
    }
}

package struct FoundItem: Equatable, Sendable {
    /// The real absolute path.
    package let path: VFSPath
    /// With its ordinary name.
    package let entry: Entry

    package init(path: VFSPath, entry: Entry) {
        self.path = path
        self.entry = entry
    }
}

package enum SearchEvent: Equatable, Sendable {
    /// One batch, never empty.
    case found([FoundItem])
    /// At most once, last before the end.
    case note(SearchNote)
}
