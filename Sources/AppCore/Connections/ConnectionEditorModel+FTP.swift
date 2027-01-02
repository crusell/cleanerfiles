import VFS

/// The options of FTP and FTPS (protocols.md section 6.9).
extension ConnectionEditorModel {
    public func set<Value>(_ option: WritableKeyPath<FTPOptions, Value>, to value: Value) {
        var new = draft
        new.options.changeFTP { $0[keyPath: option] = value }
        change(to: new)
    }
}


extension ConnectionOptions {
    mutating func changeFTP(_ body: (inout FTPOptions) -> Void) {
        guard var options = ftp else { return }
        body(&options)
        self = .ftp(options)
    }
}
