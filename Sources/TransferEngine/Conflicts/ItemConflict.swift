import EngineProtocol

/// An item can have two questions: about what has its final name, and about partial data. The answer to one must not
/// take away the answer to the other, or the item would ask in turns for ever.
extension JobItem.ItemConflict {
    /// Whether the decision fits the kind. `resume` also needs data from which the item can go on.
    func accepts(_ decision: ConflictDecision) -> Bool {
        ConflictRules.decisions(for: kind).contains(decision) && (decision != .resume || canResume)
    }

    /// Whether a choice for all conflicts of the kind decides this one. An old file is never meant by it.
    func acceptsForAll(_ choice: ConflictDecision) -> Bool { !isAboutOldFile && accepts(choice) }

    /// What the user has decided, if it was for this kind.
    func decision(for kind: ConflictKind) -> ConflictDecision? {
        kind == self.kind ? decision : kind == earlier?.kind ? earlier?.decision : nil
    }

    /// The same for partial data, or for a file with the name that a replaced file gets. The answer about one of them
    /// says nothing about the other.
    func partialDecision(aboutOldFile: Bool) -> ConflictDecision? {
        answer(besides: .fileExists).flatMap { $0.isAboutOldFile == aboutOldFile ? $0.decision : nil }
    }

    /// The answer that still counts when the item asks about `kind`.
    func answer(besides kind: ConflictKind) -> Answer? {
        let isAboutData = kind == .partialExists
        let latest = decision.map { Answer(kind: self.kind, decision: $0, isAboutOldFile: isAboutOldFile) }
        return [latest, earlier].compactMap(\.self)
            .first { ($0.kind == .partialExists) != isAboutData }
    }

    /// Without the answer about `kind`, and without a question.
    func without(_ kind: ConflictKind) -> Self? {
        answer(besides: kind).map { Self(kind: $0.kind, decision: $0.decision, isAboutOldFile: $0.isAboutOldFile) }
    }

    /// Everything that the user has decided and that still counts.
    var decisions: [ConflictDecision] { [decision, earlier?.decision].compactMap(\.self) }
}

extension ItemDetails {
    /// What the user has decided about has gone, and the decision with it: what appears under that name later is judged
    /// anew. Every kind except `partialExists` stands for the final name. A decision about the other name stays.
    mutating func dropDecision(about kind: ConflictKind = .fileExists) { conflict = conflict?.without(kind) }
}
