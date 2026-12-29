import Foundation
import VFS

/// The body of a refused request, or one key of a `DeleteObjects` result. What it means for the user depends on the
/// request and the status too (protocols.md section 7.5).
package struct S3Error: Error, Equatable {
    package let code: String
    /// Of the bucket or the endpoint, which some servers name when a request was signed for another one.
    package let region: String?

    package init(_ document: Data) throws {
        try self.init(XMLTree(document, root: "Error"))
    }

    init(_ element: XMLTree) throws {
        code = try element.required("Code")
        region = element["Region"]
    }
}
