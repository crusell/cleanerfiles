import EngineProtocol

// The arrows drawn in transfers.md sections 2.4 (jobs) and 2.5 (items). Every pair that is not drawn is rejected.
// The only exit of `failed` and `completedWithErrors` is Retry.
// Whether a name is taken at the destination can only be asked with a session, so the item's run asks it: `running`
// leads to `needsDecision` and to `skipped`.
// An arrow is added when the engine first makes that move, so some that other sections of transfers.md need are not
// here yet (roadmap.md, gap 13).

package enum TransitionError: Error, Equatable, Sendable {
    case job(from: JobState, to: JobState)
    case item(from: JobItem.State, to: JobItem.State)
    /// The job cannot finish while an item waits for a decision. It can be cancelled.
    case undecidedItems
}

extension JobState {
    package var nextStates: Set<JobState> {
        switch self {
        case .queued: [.running, .paused, .cancelled]
        case .running: [.paused, .waitingForConnection, .completed, .completedWithErrors, .failed, .cancelled]
        case .paused: [.queued, .cancelled]
        case .waitingForConnection: [.running, .paused, .cancelled]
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
            [
                .pending, .needsDecision, .skipped, .verifying, .done, .awaitingChildren, .paused,
                .waitingForConnection, .retryWait, .failed, .cancelled,
            ]
        case .needsDecision: [.pending, .skipped, .cancelled]
        case .awaitingChildren: [.done, .failed, .cancelled]
        case .verifying: [.done, .retryWait, .failed, .cancelled]
        case .paused, .waitingForConnection, .retryWait: [.pending, .cancelled]
        case .failed: [.pending]
        case .done, .skipped, .cancelled: []
        }
    }

    package func checkTransition(to next: JobItem.State) throws(TransitionError) {
        guard nextStates.contains(next) else { throw .item(from: self, to: next) }
    }
}
