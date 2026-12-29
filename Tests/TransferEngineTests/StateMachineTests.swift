import EngineProtocol
import TestSupport
import Testing
import TransferEngine

// The arrows of the two diagrams of transfers.md sections 2.4 and 2.5, and those that the queue added to them,
// transcribed by hand. A terminal state has no exit except the drawn Retry.

let drawnJobArrows: [(from: JobState, to: JobState)] = [
    (.queued, .running),
    (.queued, .paused),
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
    (.waitingForConnection, .paused),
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
    (.needsDecision, .cancelled),
    (.running, .pending),
    (.running, .needsDecision),
    (.running, .skipped),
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
    (.verifying, .cancelled),
    (.awaitingChildren, .done),
    (.awaitingChildren, .failed),
    (.awaitingChildren, .cancelled),
    (.paused, .pending),
    (.paused, .cancelled),
    (.waitingForConnection, .pending),
    (.waitingForConnection, .cancelled),
    (.retryWait, .pending),
    (.retryWait, .cancelled),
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
        #expect(accepted == 16)
        #expect(rejected == 48)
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
        #expect(accepted == 33)
        #expect(rejected == 111)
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
