import Testing

/// The tags that more than one test target uses (testing.md section 3.2).
extension Tag {
    @Tag public static var unit: Self
    @Tag public static var app: Self
    @Tag public static var fault: Self
    @Tag public static var ftp: Self
    @Tag public static var local: Self
    @Tag public static var localDisk: Self
    @Tag public static var security: Self
    @Tag public static var ssh: Self
    @Tag public static var vfs: Self
}
