import Diagnostics

/// How a file name or a path is shown in a sheet (security.md section 4.2): nothing in it can hide, break or reorder
/// what is around it.
enum VisibleName {
    /// For a name inside a sentence: a right-to-left name then does not reorder the words around it.
    static func isolated(_ name: String) -> String {
        "\u{2068}\(ServerText.escaped(name))\u{2069}"
    }
}
