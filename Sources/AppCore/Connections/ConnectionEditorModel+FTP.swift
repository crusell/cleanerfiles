import VFS

/// The options of FTP and FTPS (protocols.md section 6.9).
extension ConnectionEditorModel {
    public func choose(_ mode: FTPOptions.Mode) { changeFTP { $0.mode = mode } }

    public func choose(_ encoding: FTPOptions.Encoding) { changeFTP { $0.encoding = encoding } }

    public func choose(_ listCommand: FTPOptions.ListCommand) { changeFTP { $0.listCommand = listCommand } }

    private func changeFTP(_ body: (inout FTPOptions) -> Void) {
        var new = draft
        new.options.changeFTP(body)
        change(to: new)
    }
}

extension ConnectionSpec {
    /// An FTP login that is not anonymous cannot begin without a user name. Such a connection can still be saved.
    var lacksUser: Bool { options.ftp?.anonymous == false && (user ?? "").isEmpty }
}

extension ConnectionOptions {
    mutating func changeFTP(_ body: (inout FTPOptions) -> Void) {
        guard var options = ftp else { return }
        body(&options)
        self = .ftp(options)
    }
}
