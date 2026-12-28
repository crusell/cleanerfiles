import EngineProtocol
import TestSupport
import Testing
import TransferEngine

// Every state, listed by a switch, so that a state added later does not compile until it is listed here.

let allJobStates = listAll { (state: JobState?) in
    switch state {
    case nil: .queued
    case .queued: .running
    case .running: .paused
    case .paused: .waitingForConnection
    case .waitingForConnection: .completed
    case .completed: .completedWithErrors
    case .completedWithErrors: .failed
    case .failed: .cancelled
    case .cancelled: nil
    }
}

let allItemStates = listAll { (state: JobItem.State?) in
    switch state {
    case nil: .pending
    case .pending: .running
    case .running: .needsDecision
    case .needsDecision: .awaitingChildren
    case .awaitingChildren: .verifying
    case .verifying: .paused
    case .paused: .waitingForConnection
    case .waitingForConnection: .retryWait
    case .retryWait: .done
    case .done: .skipped
    case .skipped: .failed
    case .failed: .cancelled
    case .cancelled: nil
    }
}

private func listAll<State>(_ next: (State?) -> State?) -> [State] {
    var states: [State] = []
    while let state = next(states.last) { states.append(state) }
    return states
}

// The arrows of the two diagrams of transfers.md sections 2.4 and 2.5, transcribed by hand.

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
        for from in allJobStates {
            for to in allJobStates {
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
        for from in allItemStates {
            for to in allItemStates {
                if drawnItemArrows.contains(where: { $0 == (from, to) }) {
                    #expect(throws: Never.self) { try from.checkTransition(to: to) }
                    accepted += 1
                } else {
                    #expect(throws: TransitionError.item(from: from, to: to)) { try from.checkTransition(to: to) }
                    rejected += 1
                }
            }
        }
        #expect(accepted == 23)
        #expect(rejected == 121)
    }

    @Test func terminalStatesHaveNoExits() {
        for state: JobState in [.completed, .cancelled] {
            #expect(state.nextStates.isEmpty)
        }
        for state: JobItem.State in [.done, .skipped, .cancelled] {
            #expect(state.nextStates.isEmpty)
        }
    }

    @Test func retryIsTheOnlyExitOfAFailure() {
        #expect(JobState.completedWithErrors.nextStates == [.queued])
        #expect(JobState.failed.nextStates == [.queued])
        #expect(JobItem.State.failed.nextStates == [.pending])
    }

    @Test func aJobIsTerminalOnceItHasAnOutcome() {
        let terminal: Set<JobState> = [.completed, .completedWithErrors, .failed, .cancelled]
        for state in allJobStates {
            #expect(state.isTerminal == terminal.contains(state), "\(state)")
        }
    }
}
