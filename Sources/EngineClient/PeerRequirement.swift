import Diagnostics
import XPC

#if CFM_ADHOC_PEERS && !DEBUG
    #error("CFM_ADHOC_PEERS drops the XPC peer requirement and must not be in a release build")
#endif

/// What the engine must satisfy. nil only in a debug bundle that is signed ad hoc (security.md section 13.1).
let peerRequirement: XPCPeerRequirement? = {
    #if CFM_ADHOC_PEERS
        // bundle.sh and release.sh search the executables for the name of the flag.
        Log(.engineClient).warning("Built with CFM_ADHOC_PEERS: XPC peers are not checked")
        return nil
    #else
        return .isFromSameTeam()
    #endif
}()
