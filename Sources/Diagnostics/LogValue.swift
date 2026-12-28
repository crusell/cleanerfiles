/// A value from the network or from the user, together with the class that decides how it is redacted.
/// Its descriptions and its mirror show only the class, so it is harmless in an ordinary string.
public enum LogValue: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case host(String)
    case user(String)
    case path(String)
    case serverText(String)
    case `public`(String)

    public var description: String {
        switch self {
        case .host: "<host>"
        case .user: "<user>"
        case .path: "<path>"
        case .serverText: "<server text>"
        case .public(let text): text
        }
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, unlabeledChildren: [description]) }

    /// The unified log column of the table in security.md section 11.2.
    package var privacy: LogPrivacy {
        switch self {
        case .host, .user, .path: .hashed
        case .serverText: .private
        case .public: .public
        }
    }

    package var text: String {
        switch self {
        case .host(let text), .user(let text), .path(let text), .serverText(let text), .public(let text): text
        }
    }

    /// The same class with control characters escaped. Server text is also cut to 512 bytes.
    var cleaned: LogValue {
        switch self {
        case .host(let text): .host(escaped(text))
        case .user(let text): .user(escaped(text))
        case .path(let text): .path(escaped(text))
        case .serverText(let text): .serverText(ServerText.cleaned(text))
        case .public(let text): .public(escaped(text))
        }
    }
}

package enum LogPrivacy: Sendable {
    case hashed
    case `private`
    case `public`
}
