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

extension Timestamp {
    /// `2026-12-28T20:06:29Z`, with or without a fraction of a second, or with a zone as `+01:00` (RFC 3339). nil for
    /// anything else. Digits after the ninth of the fraction are left out.
    package init?(iso8601 text: String) {
        let halves = text.split(separator: "T", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let clock = halves[1].prefix { $0.isNumber || $0 == ":" }
        var zone = halves[1].dropFirst(clock.count)
        var nanoseconds: Int32?
        if zone.first == "." {
            let digits = zone.dropFirst().prefix { $0.isNumber }
            zone = zone.dropFirst(1 + digits.count)
            let nine = digits.prefix(9)
            guard !nine.isEmpty, let value = Int32(nine + String(repeating: "0", count: 9 - nine.count)) else {
                return nil
            }
            nanoseconds = value
        }
        let date = halves[0].split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        let time = clock.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard date.count == 3, let year = date[0], let month = date[1], let day = date[2], time.count == 3,
            let hour = time[0], let minute = time[1], let second = time[2], let offset = Self.offset(zone),
            let seconds = secondsSince1970(
                year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        else { return nil }
        self.init(
            seconds: seconds - offset, nanoseconds: nanoseconds ?? 0,
            precision: nanoseconds == nil ? .second : .nanosecond, zoneKnown: true)
    }

    /// `Thu, 29 Feb 2024 12:34:56 GMT`, the only form that a server may write (RFC 9110 section 5.6.7).
    package init?(httpDate text: String) {
        let parts = text.split(separator: " ")
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard parts.count == 6, parts[5] == "GMT", let day = Int(parts[1]),
            let month = months.firstIndex(of: String(parts[2])), let year = Int(parts[3])
        else { return nil }
        let clock = parts[4].split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard clock.count == 3, let hour = clock[0], let minute = clock[1], let second = clock[2],
            let seconds = secondsSince1970(
                year: year, month: month + 1, day: day, hour: hour, minute: minute, second: second)
        else { return nil }
        self.init(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
    }

    /// Of `Z` or `+01:00`, in seconds.
    private static func offset(_ zone: Substring) -> Int64? {
        if zone == "Z" { return 0 }
        let parts = zone.dropFirst().split(separator: ":", omittingEmptySubsequences: false).map { Int64($0) }
        guard let sign = zone.first, sign == "+" || sign == "-", parts.count == 2, let hours = parts[0],
            let minutes = parts[1], (0...23).contains(hours), (0...59).contains(minutes)
        else { return nil }
        return (hours * 60 + minutes) * (sign == "+" ? 60 : -60)
    }

    package var wholeSeconds: Timestamp {
        Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: zoneKnown)
    }
}
