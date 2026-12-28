import AppCore
import TestSupport
import Testing

@Suite(.tags(.unit, .app))
struct Unit_App_Entitlements {
    @Test("The only implementation of v1 always allows")
    func alwaysAllowed() {
        let entitlements: any Entitlements = AlwaysAllowedEntitlements()
        #expect(entitlements.isAllowed)
    }
}
