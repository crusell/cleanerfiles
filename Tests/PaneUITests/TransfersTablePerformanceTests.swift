import AppCore
import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing

@testable import PaneUI

/// testing.md section 14 and ui.md section 2.7. One sample is one tick: 20 running jobs report their progress, the
/// cells are written, laid out and drawn. The other models that follow the queue are there too, but not the SwiftUI views
/// and the icon in the Dock.
@MainActor
@Suite(.tags(.app), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_App_TransfersTable {
    private static let jobCount = 5_000
    private static let running = 20
    private static let waiting = 2_480
    private static let ticks = 100
    private static let interval = Duration.milliseconds(100)
    private static let isStrict = ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1"

    @Test(
        "One update of 5,000 rows takes at most 8 ms (p95)", .timeLimit(.minutes(5)),
        arguments: [BottomPanelState.defaultHeight, 2 * BottomPanelState.defaultHeight])
    func update(height: Double) async throws {
        let jobs = (0..<Self.jobCount).map { index in
            let state: JobState =
                index < Self.running ? .running : index < Self.running + Self.waiting ? .queued : .completed
            return TransferFixtures.job(
                "Holiday photo \(index).jpg", state,
                finishedAt: state == .completed ? Date(timeIntervalSinceNow: -60) : nil)
        }
        let pane = await TransfersPane(jobs, size: NSSize(width: 1_280, height: height))
        defer { pane.close() }
        let quitGate = QuitGate(transfers: pane.model, engine: pane.engine.engine)
        let eject = EjectModel(transfers: pane.model, leave: { _ in }, eject: { _ in })
        defer { withExtendedLifetime((quitGate, eject)) {} }
        try #require(pane.table.numberOfRows == Self.jobCount)
        let visible = pane.table.rows(in: pane.table.visibleRect)
        try #require(visible.location == 0 && visible.length <= Self.running)
        // Time for what the new window has put off, which is not part of any measurement.
        try await Task.sleep(for: .milliseconds(500))

        var samples: [Duration] = []
        var next = ContinuousClock.now
        for tick in 1...Self.ticks {
            let events = jobs.prefix(Self.running).map { job in
                EngineEvent.jobProgress(
                    TransferFixtures.progress(job.id, done: UInt64(tick) * 31_000, speed: Double(tick) * 100_000))
            }
            samples.append(
                ContinuousClock().measure {
                    for event in events { _ = pane.model.receive(event) }
                    pane.window.update()
                    CATransaction.flush()
                })
            next += Self.interval
            try await Task.sleep(until: next)
        }

        // The measurement would mean nothing if the cells had not changed or had not been drawn.
        let cell = try pane.cell(0, "progress", as: TransferProgressCell.self)
        #expect(cell.percent == 0.96875.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)))
        #expect(cell.layer?.needsDisplay() == false)
        report("update.height\(Int(height)) (\(visible.length) rows)", samples)
        if Self.isStrict {
            #expect(Self.p95(samples) <= .milliseconds(8))
        }
    }

    @Test("The model alone, with all 5,000 jobs running", .timeLimit(.minutes(5)))
    func modelAlone() async {
        let jobs = (0..<Self.jobCount).map { TransferFixtures.job("file \($0)", .running) }
        let engine = FakeTransferEngine()
        engine.jobs = jobs
        let model = TransferQueueModel(engine: engine.engine)
        await model.load()

        var samples: [Duration] = []
        for tick in 1...10 {
            let events = jobs.map {
                EngineEvent.jobProgress(TransferFixtures.progress($0.id, done: UInt64(tick) * 31_000))
            }
            samples.append(
                ContinuousClock().measure {
                    for event in events { _ = model.receive(event) }
                })
        }
        report("model.tickOf5000Events", samples)
    }

    private static func p95(_ values: [Duration]) -> Duration {
        values.sorted()[(values.count * 95 + 99) / 100 - 1]
    }

    private func report(_ name: String, _ values: [Duration]) {
        func ms(_ duration: Duration) -> String { String(format: "%.2f ms", duration / .milliseconds(1)) }
        var load = [0.0, 0, 0]
        getloadavg(&load, 3)
        print(
            "Perf_App_TransfersTable: \(name) median \(ms(values.sorted()[values.count / 2])), "
                + "p95 \(ms(Self.p95(values))), max \(ms(values.max()!)), n \(values.count), "
                + "load average \(load.map { String(format: "%.1f", $0) }.joined(separator: " "))")
    }
}
