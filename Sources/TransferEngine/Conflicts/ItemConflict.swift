import EngineProtocol

/// An item can have two questions: about what has its final name, and about partial data. The answer to one must not
/// take away the answer to the other, or the item would ask in turns for ever.
extension JobItem.ItemConflict {
    /// `resume` needs data from which the item can go on.
    func accepts(_ decision: ConflictDecision) -> Bool { decision != .resume || canResume }

    /// What the user has decided, if it was for this kind.
    func decision(for kind: ConflictKind) -> ConflictDecision? {
        kind == self.kind ? decision : kind == earlier?.kind ? earlier?.decision : nil
    }

    /// The answer that still counts when the item asks about `kind`.
    func answer(besides kind: ConflictKind) -> Answer? {
        let isAboutData = kind == .partialExists
        return [decision.map { Answer(kind: self.kind, decision: $0) }, earlier].compactMap(\.self)
            .first { ($0.kind == .partialExists) != isAboutData }
    }

    /// Without the answer about `kind`, and without a question.
    func without(_ kind: ConflictKind) -> Self? {
        answer(besides: kind).map { Self(kind: $0.kind, decision: $0.decision) }
    }

    /// Everything that the user has decided and that still counts.
    var decisions: [ConflictDecision] { [decision, earlier?.decision].compactMap(\.self) }
}

extension ItemDetails {
    /// What the user has decided about has gone, and the decision with it: what appears under the final name later is
    /// judged anew. A decision about partial data stays.
    mutating func dropDecision() { conflict = conflict?.without(.fileExists) }

    /// The same for a decision about partial data. One about the final name stays.
    mutating func dropPartialDecision() { conflict = conflict?.without(.partialExists) }
}
