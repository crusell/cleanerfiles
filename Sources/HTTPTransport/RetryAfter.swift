import Foundation
import VFS

extension HTTPResponse {
    /// The seconds after which the server wants to be asked again (`Retry-After`, RFC 9110 section 10.2.3), at most
    /// `VFSError.maxRetryAfter`. nil if it does not say so in a valid way, or names a time that has passed.
    ///
    /// A date counts from the `Date` of the same response, and is nil without one: the clock of this computer can differ.
    package var retryAfter: Int? {
        guard let value = self["Retry-After"]?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) {
            // Only digits, so nil means that it is too large.
            return min(Int(value) ?? .max, VFSError.maxRetryAfter)
        }
        guard let date = Timestamp(httpDate: value), let now = self["Date"].flatMap(Timestamp.init(httpDate:)),
            date.seconds >= now.seconds
        else { return nil }
        return Int(min(date.seconds - now.seconds, Int64(VFSError.maxRetryAfter)))
    }
}
