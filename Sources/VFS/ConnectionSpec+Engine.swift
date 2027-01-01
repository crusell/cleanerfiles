extension ConnectionSpec {
    /// Without the name and what only the app reads: a change of those must not cost a transfer its session.
    package var forEngine: ConnectionSpec {
        var copy = self
        copy.name = ""
        copy.groupID = nil
        copy.sortIndex = 0
        copy.isFavourite = false
        copy.localFolder = nil
        copy.syncWithICloud = false
        return copy
    }
}
