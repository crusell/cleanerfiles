import TestSupport
import Testing
import TransferEngine

/// 1,000 bytes at the start of every 250 ms, from `from` until before `until`.
private func steady(_ meter: inout ThroughputMeter, from: Int = 0, until: Int, bytes: UInt64 = 1_000) {
    for time in stride(from: from, to: until, by: 250) {
        meter.add(bytes, at: .milliseconds(time))
    }
}

@Suite(.tags(.unit))
struct Unit_Transfer_ThroughputMeter {
    @Test func aSteadyRate() {
        var meter = ThroughputMeter(startedAt: .seconds(100))
        steady(&meter, from: 100_000, until: 130_000)
        #expect(meter.bytesPerSecond(at: .milliseconds(129_999)) == 4_000)
        #expect(meter.secondsLeft(bytesLeft: 8_000, totalsAreEstimates: false, at: .milliseconds(129_999)) != nil)
    }

    @Test func theFirstFiveSecondsDivideByTheElapsedTime() {
        var meter = ThroughputMeter(startedAt: .seconds(100))
        #expect(meter.bytesPerSecond(at: .seconds(100)) == nil)
        #expect(meter.bytesPerSecond(at: .seconds(99)) == nil)
        meter.add(1_000, at: .seconds(100))
        #expect(meter.bytesPerSecond(at: .seconds(100)) == nil)
        #expect(meter.bytesPerSecond(at: .seconds(102)) == 500)
        #expect(meter.bytesPerSecond(at: .seconds(104)) == 250)
    }

    @Test func aBurstLeavesTheFiveSecondWindow() {
        var meter = ThroughputMeter(startedAt: .zero)
        meter.add(10_000, at: .seconds(1))
        #expect(meter.bytesPerSecond(at: .milliseconds(5_999)) == 2_000)
        #expect(meter.bytesPerSecond(at: .seconds(6)) == 0)
    }

    @Test func noTimeLeftWhileTotalsAreEstimatesOrInTheFirstThreeSeconds() {
        var meter = ThroughputMeter(startedAt: .seconds(10))
        meter.add(3_000, at: .seconds(10))
        #expect(meter.secondsLeft(bytesLeft: 100, totalsAreEstimates: false, at: .milliseconds(12_999)) == nil)
        #expect(meter.secondsLeft(bytesLeft: 4_000, totalsAreEstimates: false, at: .seconds(13)) == 4)
        #expect(meter.secondsLeft(bytesLeft: 4_000, totalsAreEstimates: true, at: .seconds(13)) == nil)
    }

    @Test func noTimeLeftWhenTheSpeedIsZero() {
        var meter = ThroughputMeter(startedAt: .zero)
        #expect(meter.secondsLeft(bytesLeft: 100, totalsAreEstimates: false, at: .seconds(10)) == nil)
        #expect(meter.secondsLeft(bytesLeft: 0, totalsAreEstimates: false, at: .seconds(10)) == nil)
        meter.add(0, at: .seconds(10))
        #expect(meter.secondsLeft(bytesLeft: 100, totalsAreEstimates: false, at: .seconds(10)) == nil)
    }

    @Test func timeLeftUsesTwentySeconds() {
        var meter = ThroughputMeter(startedAt: .zero)
        steady(&meter, until: 20_000, bytes: 3_000)
        steady(&meter, from: 20_000, until: 30_000)
        // The last 20 s: 10 s at 12,000 B/s and 10 s at 4,000 B/s.
        let at = Duration.milliseconds(29_999)
        #expect(meter.bytesPerSecond(at: at) == 4_000)
        #expect(meter.secondsLeft(bytesLeft: 80_000, totalsAreEstimates: false, at: at) == 10)
    }

    @Test func longGaps() {
        var meter = ThroughputMeter(startedAt: .zero)
        steady(&meter, until: 10_000)
        #expect(meter.bytesPerSecond(at: .seconds(3_600)) == 0)
        #expect(meter.secondsLeft(bytesLeft: 100, totalsAreEstimates: false, at: .seconds(3_600)) == nil)
        meter.add(5_000, at: .seconds(3_600))
        #expect(meter.bytesPerSecond(at: .seconds(3_600)) == 1_000)
        #expect(meter.secondsLeft(bytesLeft: 500, totalsAreEstimates: false, at: .seconds(3_600)) == 2)
    }

    @Test func largeNumbersNeitherTrapNorBecomeInfinite() throws {
        var meter = ThroughputMeter(startedAt: .zero)
        meter.add(.max, at: .zero)
        meter.add(.max, at: .zero)
        let early = try #require(meter.bytesPerSecond(at: Duration(secondsComponent: 0, attosecondsComponent: 1)))
        #expect(early.isFinite)
        let left = try #require(meter.secondsLeft(bytesLeft: .max, totalsAreEstimates: false, at: .seconds(3)))
        #expect(left.isFinite)

        let far = Duration.seconds(Int64.max)
        meter.add(1, at: far)
        #expect(meter.bytesPerSecond(at: far) != nil)
    }
}
