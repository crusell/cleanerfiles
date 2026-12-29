/// For dates that a server lists. nil outside the years 1 to 9999, and for a date or time that does not exist in the
/// Gregorian calendar.
package func secondsSince1970(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Int64? {
    let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    let lengths = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard (1...9999).contains(year), (1...12).contains(month), (1...lengths[month - 1]).contains(day),
        (0...23).contains(hour),
        (0...59).contains(minute), (0...59).contains(second)
    else { return nil }
    let before = year - 1
    let days =
        before * 365 + before / 4 - before / 100 + before / 400 + lengths[..<(month - 1)].reduce(0, +) + day - 1
        - 719_162  // days from the year 1 to 1970
    return Int64(((days * 24 + hour) * 60 + minute) * 60 + second)
}
