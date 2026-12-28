/// Three crashes within 60 s stop the automatic relaunch (transfers.md section 16). Times are measured from any fixed
/// moment.
struct RelaunchPolicy: Sendable {
    private static let window = Duration.seconds(60)
    private static let limit = 3

    private var crashes: [Duration] = []

    /// False when the engine must not be relaunched automatically any more.
    mutating func allowsRelaunch(afterCrashAt time: Duration) -> Bool {
        crashes.removeAll { time - $0 > Self.window }
        crashes.append(time)
        return crashes.count < Self.limit
    }
}
