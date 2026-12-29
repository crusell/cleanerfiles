import TestSupport
import Testing

@testable import VFS

@Suite(.tags(.unit)) struct Unit_VFS_Dates {
    @Test(arguments: [
        ("2026-12-28T20:06:29Z", 1_798_488_389), ("2026-12-28T21:36:29+01:30", 1_798_488_389),
        ("2026-12-28T15:06:29-05:00", 1_798_488_389), ("2024-02-29T12:34:56+00:00", 1_709_210_096),
        ("1970-01-01T00:00:00Z", 0), ("1969-12-31T23:59:59Z", -1),
    ])
    func aDateIsRead(_ text: String, _ seconds: Int64) {
        #expect(
            Timestamp(iso8601: text)
                == Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true))
    }

    @Test(arguments: [
        (".5", 500_000_000), (".904", 904_000_000), (".000000001", 1), (".1234567899", 123_456_789), (".0", 0),
    ])
    func aFractionIsKept(_ fraction: String, _ nanoseconds: Int32) {
        for zone in ["Z", "+01:00"] {
            let date = Timestamp(iso8601: "2026-12-28T20:06:29\(fraction)\(zone)")
            #expect(date?.nanoseconds == nanoseconds)
            #expect(date?.precision == .nanosecond)
            #expect(date?.seconds == (zone == "Z" ? 1_798_488_389 : 1_798_484_789))
            #expect(
                date?.wholeSeconds
                    == date.map { Timestamp(seconds: $0.seconds, nanoseconds: 0, precision: .second, zoneKnown: true) })
        }
    }

    @Test(arguments: [
        "", "T", "2026-12-28", "2026-12-28T20:06:29", "2026-12-28T20:06:29+0100", "2026-12-28T20:06:29+01",
        "2026-12-28T20:06:29+24:00", "2026-12-28T20:06:29+-1:00", "2026-12-28T20:06:29.Z", "2026-12-28T20:06:29.²Z",
        "2026-12-28T20:06Z", "2026-13-28T20:06:29Z", "2026-02-29T20:06:29Z", "2026-12-28T24:00:00Z", "--T::Z",
        "2026-12-28 20:06:29Z", "2026-12-28T20:06:29Zx", "2026-12-28T20:06:29ZT", "٢٠٢٦-12-28T20:06:29Z",
    ])
    func anythingElseIsNoDate(_ text: String) {
        #expect(Timestamp(iso8601: text) == nil)
    }
}
