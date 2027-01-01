import Diagnostics

/// How a file name or a path is shown in a sentence (security.md section 4.2): nothing in it can hide, break or reorder
/// what is around it.
package enum VisibleName {
    /// For a name inside a sentence: a right-to-left name then does not reorder the words around it.
    package static func isolated(_ name: String) -> String {
        "\u{2068}\(ServerText.escaped(name))\u{2069}"
    }

    /// For a text of a server, which can have more than one line and is cut when it is long.
    package static func isolated(serverText text: String) -> String {
        "\u{2068}\(ServerText.cleaned(text))\u{2069}"
    }
}
