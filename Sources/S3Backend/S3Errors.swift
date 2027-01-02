import Foundation
import VFS

/// The table of protocols.md section 7.5.
func vfsError(_ error: any Error, at path: VFSPath, _ operation: String) -> VFSError {
    let refusal: S3Refusal
    switch error {
    case let error as VFSError: return error
    // An error document that came with status 200.
    case let error as S3Error: refusal = S3Refusal(status: 200, code: error.code)
    case let error as S3Refusal: refusal = error
    case is CancellationError: return .cancelled
    default: return .other(domain: "s3", code: 0, message: "The request failed")
    }
    let code = refusal.code ?? ""
    switch code {
    case "NoSuchKey", "NoSuchBucket": return .notFound(path)
    case "AccessDenied": return .permissionDenied(path)
    case _ where refusal.isAboutTheKeys: return .authenticationFailed(reason: code)
    case "SlowDown", "ServiceUnavailable", "InternalError": return .serverBusy(retryAfter: refusal.retryAfter)
    case "RequestTimeout": return .timedOut
    case "InvalidBucketName", "KeyTooLongError": return .nameInvalid(path.components.last?.display ?? "")
    case "NotImplemented": return .unsupported(operation: operation)
    default: break
    }
    if code.contains("Quota") { return .quotaExceeded }
    switch refusal.status {
    case 404: return .notFound(path)
    case 403: return .permissionDenied(path)
    case 408: return .timedOut
    // 502 and 504 come from a proxy in front of the store.
    case 429, 500, 502, 503, 504: return .serverBusy(retryAfter: refusal.retryAfter)
    case 507: return .insufficientSpace
    case 405, 501: return .unsupported(operation: operation)
    default: return .other(domain: "s3", code: refusal.status, message: code)
    }
}

extension S3Refusal {
    /// The keys no longer work for any request. A signature can be refused for one request alone.
    var endsTheLogin: Bool { ["InvalidAccessKeyId", "ExpiredToken", "InvalidToken"].contains(code) }

    var isAboutTheKeys: Bool {
        ["InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken", "InvalidToken"].contains(code)
    }
}
