extension VFSError {
    /// The longest time in seconds that a server can keep an item waiting. It names the time itself (`Retry-After`), and
    /// must not hold an item for hours.
    package static let maxRetryAfter = 300
}
