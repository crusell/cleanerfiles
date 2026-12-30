import EngineProtocol

/// A question of the engine that has no answer yet.
struct OpenQuestion {
    var conflict: Conflict
    /// Counts the arrivals. A newer question for the same item keeps the number.
    let number: Int
    /// The number of the last request sent when it came, as in `TransferQueueModel.eventMarks`.
    var mark: Int

    /// Whether an answer for all of the kind of `other`, of the same job, can be about this one.
    func isAlike(_ other: Conflict) -> Bool {
        conflict.kind == other.kind && !conflict.isAboutOldFile
    }
}

/// The open questions of one job, in the order of their numbers. A job can have thousands, so what each event needs
/// does not go through them all.
struct OpenQuestions {
    private(set) var list: [OpenQuestion] = []
    private var numbers: [JobItemID: Int] = [:]

    subscript(item: JobItemID) -> OpenQuestion? {
        numbers[item].map { list[position(of: $0)] }
    }

    /// A newer one for the same item takes the place of the old one.
    mutating func add(_ question: OpenQuestion) {
        let item = question.conflict.itemID
        if let number = numbers[item] {
            let index = position(of: number)
            list[index].conflict = question.conflict
            list[index].mark = question.mark
        } else {
            numbers[item] = question.number
            list.insert(question, at: position(of: question.number))
        }
    }

    mutating func removeAll(where isRemoved: (OpenQuestion) -> Bool) {
        list.removeAll { question in
            guard isRemoved(question) else { return false }
            numbers[question.conflict.itemID] = nil
            return true
        }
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
