import FTPBackend
import Foundation

extension CertificateTrust {
    /// The check of one FTPS session. `prompts` are those of the attempt that opens it, nil for a further session of a
    /// link that stands (`openSession`), which has nobody to ask.
    func ftpVerifier(prompts: ConnectionPrompts?) -> CertificateVerifier {
        { chain, use in
            let chain = chain.map { Data($0) }
            switch use {
            case .control: try await self.verify(chain, prompts: prompts)
            // The session keeps the verifier of its first login, whose prompts could still ask, and it logs in again
            // in the middle of a transfer (protocols.md section 2.3 rule 4).
            case .reconnection: try await self.verify(chain, prompts: nil)
            case .data: try self.verifyDataConnection(chain)
            }
        }
    }
}
