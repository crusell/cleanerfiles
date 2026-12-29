import Foundation
import VFS

/// Turns the dates of a `LIST` listing, which are in the server's zone and can lack a year, into timestamps.
struct ServerClock {
    private let timeZone: TimeZone
    /// The time that a clock on the server's wall shows, counted as if it were UTC.
    private let now: Int64
    private let year: Int
    /// What follows the numbers of a Japanese or Chinese date, in the encoding of the server.
    let monthMark: Data
    let dayMark: Data
    let yearMark: Data

    init(timeZone: TimeZone, encoding: String.Encoding, now: Date) {
        let mark = { (text: String) in text.data(using: encoding) ?? Data(text.utf8) }
        (monthMark, dayMark, yearMark) = (mark("月"), mark("日"), mark("年"))
        self.timeZone = timeZone
        let local = now + TimeInterval(timeZone.secondsFromGMT(for: now))
        self.now = Int64(local.timeIntervalSince1970)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        year = calendar.component(.year, from: local)
    }

    /// nil for a date that does not exist. Without a year it is the last such date up to a day from now, because the
    /// zone may be set wrongly or the server's clock may be ahead.
    func timestamp(
        year: Int?, month: Int, day: Int, time: (hour: Int, minute: Int)?
    ) -> Timestamp? {
        let years = year.map { [$0] } ?? [self.year + 1, self.year, self.year - 1]
        let local = years.lazy.compactMap {
            secondsSince1970(
                year: $0, month: month, day: day, hour: time?.hour ?? 0, minute: time?.minute ?? 0, second: 0)
        }.first { year != nil || $0 <= now + 86_400 }
        guard let local else { return nil }
        // The offset depends on the time in UTC, so the second look corrects the first near a change of the clocks.
        let guess = local - offset(at: local)
        return Timestamp(
            seconds: local - offset(at: guess), nanoseconds: 0, precision: time == nil ? .day : .minute,
            zoneKnown: false)
    }

    private func offset(at seconds: Int64) -> Int64 {
        Int64(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(seconds))))
    }
}
