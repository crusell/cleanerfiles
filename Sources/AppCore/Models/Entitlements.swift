/// The seam for a later licence or trial (architecture.md section 11).
public protocol Entitlements: Sendable {
    var isAllowed: Bool { get }
}

public struct AlwaysAllowedEntitlements: Entitlements {
    public init() {}

    public var isAllowed: Bool { true }
}
