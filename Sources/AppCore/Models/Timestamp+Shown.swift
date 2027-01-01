import Foundation
import VFS

extension Timestamp {
    /// The date to format in `timeZone`. For a timestamp that is known only to the day it is noon of that day there: such
    /// a one is midnight in the zone of the server, which it does not name, and the user's zone must not make it another
    /// day. Right for servers from UTC-10 to UTC+13; the few zones outside have the same midnights as a zone inside, a day
    /// apart.
    package func shownDate(in timeZone: TimeZone) -> Date {
        guard precision == .day else { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
        let days = (Double(seconds + 13 * 3_600) / 86_400).rounded(.down)
        let noon = Date(timeIntervalSince1970: days * 86_400 + 43_200)
        return noon - TimeInterval(timeZone.secondsFromGMT(for: noon))
    }
}
