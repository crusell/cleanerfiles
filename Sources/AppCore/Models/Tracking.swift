import Observation

/// Calls `onChange` once, in the same step as the next change of what `read` reads and before it takes effect.
@MainActor package func track<Owner: AnyObject & Sendable>(
    for owner: Owner, _ read: () -> Void, onChange: @escaping @MainActor (Owner) -> Void
) {
    withObservationTracking(read) { [weak owner] in
        MainActor.assumeIsolated {
            if let owner { onChange(owner) }
        }
    }
}
