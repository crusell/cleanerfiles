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
}

extension ItemDetails {
    /// What the user has decided about has gone, and the decision with it: what appears under the final name later is
    /// judged anew. A decision about partial data stays.
    mutating func dropDecision() { keepAnswer(besides: .fileExists) }

    /// The same for a decision about partial data. One about the final name stays.
    mutating func dropPartialDecision() { keepAnswer(besides: .partialExists) }

    private mutating func keepAnswer(besides kind: ConflictKind) {
        conflict = conflict?.answer(besides: kind).map { JobItem.ItemConflict(kind: $0.kind, decision: $0.decision) }
    }
}
