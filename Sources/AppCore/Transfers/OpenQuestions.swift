import EngineProtocol

/// A question of the engine that has no answer yet.
struct OpenQuestion {
    var conflict: Conflict
    /// Counts the arrivals. A newer question for the same item keeps the number.
    let number: Int
    /// The number of the last request sent when it came, as in `TransferQueueModel.eventMarks`.
    var mark: Int

    /// Whether an answer to one of them for all of its kind, in the same job, can be about the other. An answer about an
    /// old file is about that file only.
    func isAlike(_ other: Conflict) -> Bool {
        conflict.kind == other.kind && !conflict.isAboutOldFile && !other.isAboutOldFile
    }

    /// Whether the engine takes this answer for it, if it is one for all of its kind.
    func accepts(_ choice: ConflictDecision) -> Bool {
        !conflict.isAboutOldFile && (choice != .resume || conflict.canResume)
    }

    /// Whether the engine has answered it with one of `choices`, which are of a later event: it was on its way to the app
    /// when the user gave an answer for all.
    func isAnswered(by choices: [ConflictKind: ConflictDecision]) -> Bool {
        guard let choice = choices[conflict.kind], choice != conflict.rememberedChoice else { return false }
        return accepts(choice)
    }
}

/// The open questions of one job, in the order of their numbers. A job can have thousands, so what each event needs
/// does not go through them all.
struct OpenQuestions {
    private(set) var list: [OpenQuestion] = []
    private var numbers: [JobItemID: Int] = [:]
    /// Of each kind, without those about an old file.
    private var counts: [ConflictKind: Int] = [:]

    subscript(item: JobItemID) -> OpenQuestion? {
        numbers[item].map { list[position(of: $0)] }
    }

    /// How many others are alike `conflict`.
    func count(alike conflict: Conflict) -> Int {
        guard !conflict.isAboutOldFile else { return 0 }
        return counts[conflict.kind, default: 0] - (self[conflict.itemID]?.isAlike(conflict) == true ? 1 : 0)
    }

    private mutating func count(_ conflict: Conflict, _ change: Int) {
        if !conflict.isAboutOldFile { counts[conflict.kind, default: 0] += change }
    }

    /// A newer one for the same item takes the place of the old one.
    mutating func add(_ question: OpenQuestion) {
        let item = question.conflict.itemID
        count(question.conflict, 1)
        if let number = numbers[item] {
            let index = position(of: number)
            count(list[index].conflict, -1)
            list[index].conflict = question.conflict
            list[index].mark = question.mark
        } else {
            numbers[item] = question.number
            list.insert(question, at: position(of: question.number))
        }
    }

    mutating func removeAll(where isRemoved: (OpenQuestion) -> Bool) {
        let removed = list.filter(isRemoved)
        guard !removed.isEmpty else { return }
        for question in removed {
            numbers[question.conflict.itemID] = nil
            count(question.conflict, -1)
        }
        list.removeAll { numbers[$0.conflict.itemID] == nil }
    }

    /// Of the first question that does not have a lower number.
    private func position(of number: Int) -> Int {
        var range = list.startIndex..<list.endIndex
        while !range.isEmpty {
            let middle = (range.lowerBound + range.upperBound) / 2
            range = list[middle].number < number ? middle + 1..<range.upperBound : range.lowerBound..<middle
        }
        return range.lowerBound
    }
}
