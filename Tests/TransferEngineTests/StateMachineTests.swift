import EngineProtocol
import TestSupport
import Testing
import TransferEngine

// The arrows of the two diagrams of transfers.md sections 2.4 and 2.5, transcribed by hand. A terminal state has no
// exit except the drawn Retry.

let drawnJobArrows: [(from: JobState, to: JobState)] = [
    (.queued, .running),
    (.queued, .cancelled),
    (.running, .paused),
    (.running, .waitingForConnection),
    (.running, .completed),
    (.running, .completedWithErrors),
    (.running, .failed),
    (.running, .cancelled),
    (.paused, .queued),
    (.paused, .cancelled),
    (.waitingForConnection, .running),
    (.waitingForConnection, .cancelled),
    (.completedWithErrors, .queued),
    (.failed, .queued),
]

let drawnItemArrows: [(from: JobItem.State, to: JobItem.State)] = [
    (.pending, .running),
    (.pending, .needsDecision),
    (.pending, .skipped),
    (.pending, .failed),
    (.pending, .cancelled),
    (.needsDecision, .pending),
    (.needsDecision, .skipped),
    (.running, .verifying),
    (.running, .done),
    (.running, .awaitingChildren),
    (.running, .paused),
    (.running, .waitingForConnection),
    (.running, .retryWait),
    (.running, .failed),
    (.running, .cancelled),
    (.verifying, .done),
    (.verifying, .retryWait),
    (.verifying, .failed),
    (.awaitingChildren, .done),
    (.awaitingChildren, .failed),
    (.paused, .pending),
    (.waitingForConnection, .pending),
    (.retryWait, .pending),
    (.failed, .pending),
]

@Suite(.tags(.unit))
struct Unit_Transfer_StateMachine {
    @Test func jobTransitionsAreExactlyTheDrawnOnes() {
        var accepted = 0
        var rejected = 0
        for from in JobState.allCases {
            for to in JobState.allCases {
                if drawnJobArrows.contains(where: { $0 == (from, to) }) {
                    #expect(throws: Never.self) { try from.checkTransition(to: to) }
                    accepted += 1
                } else {
                    #expect(throws: TransitionError.job(from: from, to: to)) { try from.checkTransition(to: to) }
                    rejected += 1
                }
            }
        }
        #expect(accepted == 14)
        #expect(rejected == 50)
    }

    @Test func itemTransitionsAreExactlyTheDrawnOnes() {
        var accepted = 0
        var rejected = 0
        for from in JobItem.State.allCases {
            for to in JobItem.State.allCases {
                if drawnItemArrows.contains(where: { $0 == (from, to) }) {
                    #expect(throws: Never.self) { try from.checkTransition(to: to) }
                    accepted += 1
                } else {
                    #expect(throws: TransitionError.item(from: from, to: to)) { try from.checkTransition(to: to) }
                    rejected += 1
                }
            }
        }
        #expect(accepted == 24)
        #expect(rejected == 120)
    }

    @Test func aJobIsTerminalOnceItHasAnOutcome() {
        let terminal: Set<JobState> = [.completed, .completedWithErrors, .failed, .cancelled]
        for state in JobState.allCases {
            #expect(state.isTerminal == terminal.contains(state), "\(state)")
        }
    }

    @Test func anItemIsTerminalOnceItHasAnOutcome() {
        let terminal: Set<JobItem.State> = [.done, .skipped, .failed, .cancelled]
        for state in JobItem.State.allCases {
            #expect(state.isTerminal == terminal.contains(state), "\(state)")
        }
    }
}
