import VFS

/// The values of the FTP options. An encoding and a command are named as everywhere, whatever the language.
extension ConnectionEditorTexts {
    static func name(_ mode: FTPOptions.Mode) -> String {
        switch mode {
        case .passive: text("connections.editor.mode.passive")
        case .active: text("connections.editor.mode.active")
        }
    }

    static func name(_ encoding: FTPOptions.Encoding) -> String {
        switch encoding {
        case .utf8: "UTF-8"
        case .windows1252: "Windows-1252"
        case .latin1: "ISO 8859-1"
        case .cp437: "CP437"
        case .windows1251: "Windows-1251"
        case .shiftJIS: "Shift JIS"
        case .gbk: "GBK"
        case .big5: "Big5"
        case .eucKR: "EUC-KR"
        }
    }

    static func name(_ listCommand: FTPOptions.ListCommand) -> String {
        switch listCommand {
        case .automatic: text("connections.editor.listCommand.automatic")
        case .listAll: "LIST -a"
        case .list: "LIST"
        }
    }
}
