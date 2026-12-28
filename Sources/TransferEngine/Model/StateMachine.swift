import EngineProtocol

// The arrows drawn in transfers.md sections 2.4 (jobs) and 2.5 (items). Every pair that is not drawn is rejected.
// The only exit of `failed` and `completedWithErrors` is Retry.

package enum TransitionError: Error, Equatable, Sendable {
    case job(from: JobState, to: JobState)
    case item(from: JobItem.State, to: JobItem.State)
    /// The job cannot finish while an item waits for a decision. It can be cancelled.
    case undecidedItems
}

extension JobState {
    package var nextStates: Set<JobState> {
        switch self {
        case .queued: [.running, .cancelled]
        case .running: [.paused, .waitingForConnection, .completed, .completedWithErrors, .failed, .cancelled]
        case .paused: [.queued, .cancelled]
        case .waitingForConnection: [.running, .cancelled]
        case .completedWithErrors, .failed: [.queued]
        case .completed, .cancelled: []
        }
    }

    package func checkTransition(to next: JobState) throws(TransitionError) {
        guard nextStates.contains(next) else { throw .job(from: self, to: next) }
    }
}

extension JobItem.State {
    /// The item has an outcome. Only Retry leads out of `failed`.
    package var isTerminal: Bool {
        switch self {
        case .done, .skipped, .failed, .cancelled: true
        case .pending, .running, .needsDecision, .awaitingChildren, .verifying, .paused, .waitingForConnection,
            .retryWait:
            false
        }
    }

    package var nextStates: Set<JobItem.State> {
        switch self {
        case .pending: [.running, .needsDecision, .skipped, .failed, .cancelled]
        case .running:
            [.verifying, .done, .awaitingChildren, .paused, .waitingForConnection, .retryWait, .failed, .cancelled]
        case .needsDecision: [.pending, .skipped]
        case .awaitingChildren: [.done, .failed]
        case .verifying: [.done, .retryWait, .failed]
        case .paused, .waitingForConnection, .retryWait, .failed: [.pending]
        case .done, .skipped, .cancelled: []
        }
    }

    package func checkTransition(to next: JobItem.State) throws(TransitionError) {
        guard nextStates.contains(next) else { throw .item(from: self, to: next) }
    }
}
