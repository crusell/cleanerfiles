import Foundation
import VFS

/// What belongs together in a left and a right directory (transfers.md section 18.3, step 3).
enum NameMatch: Equatable {
    case left(Entry)
    case right(Entry)
    case pair(Entry, Entry)
    /// The names differ only by case, or several of one side stand for the same one. At least one is there.
    case collision(Entry?, Entry?)
}

/// Two names are the same item when their bytes are equal, or their text in any Unicode normalisation. When one of the
/// sides is case-insensitive, those that differ only by case cannot both exist there, so they are a collision.
///
/// In the order of the left listing, then of the right one.
func matchNames(_ left: [Entry], _ right: [Entry], ignoringCase: Bool) throws -> [NameMatch] {
    var indices: [NameKey: Int] = [:]
    var groups: [NameGroup] = []
    indices.reserveCapacity(max(left.count, right.count))
    groups.reserveCapacity(max(left.count, right.count))
    func add(_ entries: [Entry], to side: WritableKeyPath<NameGroup, [Entry]>) throws {
        for (count, entry) in entries.enumerated() {
            if count.isMultiple(of: 1_000) { try Task.checkCancellation() }
            let key = NameKey(entry.name, ignoringCase: ignoringCase)
            if let index = indices[key] {
                groups[index][keyPath: side].append(entry)
            } else {
                indices[key] = groups.count
                var group = NameGroup()
                group[keyPath: side].append(entry)
                groups.append(group)
            }
        }
    }
    try add(left, to: \.left)
    try add(right, to: \.right)
    return groups.flatMap { $0.matches(ignoringCase: ignoringCase) }
}

/// Swift compares and hashes text by canonical equivalence, so no name has to be normalised.
private enum NameKey: Hashable {
    case text(String)
    case bytes(Data)

    init(_ name: FileName, ignoringCase: Bool) {
        guard let text = String(validating: name.raw, as: UTF8.self) else {
            self = .bytes(name.raw)
            return
        }
        self = .text(ignoringCase ? text.folding(options: .caseInsensitive, locale: nil) : text)
    }
}

/// The entries of both sides with one key.
private struct NameGroup {
    var left: [Entry] = []
    var right: [Entry] = []

    func matches(ignoringCase: Bool) -> [NameMatch] {
        if left.count == 1, right.count == 1 {
            let isSame =
                NameKey(left[0].name, ignoringCase: false) == NameKey(right[0].name, ignoringCase: false)
            return [isSame ? .pair(left[0], right[0]) : .collision(left[0], right[0])]
        }
        // Names that both sides hold side by side are no problem for either.
        let leftNames = Set(left.map(\.name))
        let areUnique = leftNames.count == left.count && Set(right.map(\.name)).count == right.count
        if areUnique, leftNames == Set(right.map(\.name)) {
            return left.compactMap { entry in partner(of: entry).map { .pair(entry, $0) } }
        }
        if left.count + right.count == 1 || (areUnique && !ignoringCase && (left.isEmpty || right.isEmpty)) {
            return left.map { .left($0) } + right.map { .right($0) }
        }
        return left.map { .collision($0, partner(of: $0)) }
            + right.filter { !leftNames.contains($0.name) }.map { .collision(nil, $0) }
    }

    private func partner(of entry: Entry) -> Entry? {
        right.first { $0.name == entry.name }
    }
}
