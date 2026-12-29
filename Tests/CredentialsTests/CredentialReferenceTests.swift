import Credentials
import Foundation
import TestSupport
import Testing
import VFS

@Suite(.tags(.unit, .app))
struct Unit_App_CredentialsReference {
    private let id = UUID()

    private func binding(_ reference: CredentialReference?) throws -> String {
        String(decoding: try #require(reference).binding, as: UTF8.self)
    }

    @Test func protocolNamesEqualThoseOfTheStoredConnections() {
        #expect(
            CredentialProtocol.allCases.map(\.rawValue)
                == ConnectionProtocol.allCases.filter { !$0.isMountedBySystem }.map(\.rawValue))
    }

    @Test(arguments: [
        (CredentialProtocol.sftp, "v1|sftp|files.example.com|2222|alice", "SFTP password"),
        (.scp, "v1|scp|files.example.com|2222|alice", "SFTP password"),
        (.ftp, "v1|ftp|files.example.com|2222|alice", "FTP password"),
        (.ftpsExplicit, "v1|ftpsExplicit|files.example.com|2222|alice", "FTP password"),
        (.ftpsImplicit, "v1|ftpsImplicit|files.example.com|2222|alice", "FTP password"),
        (.webdav, "v1|webdav|files.example.com|2222|alice", "WebDAV password"),
        (.s3, "v1|s3|files.example.com|2222|alice", "S3 secret access key"),
    ])
    func connectionReference(proto: CredentialProtocol, text: String, description: String) throws {
        let reference = try #require(
            CredentialReference.connection(id, protocol: proto, host: "Files.Example.COM", port: 2222, user: "alice"))
        #expect(try binding(reference) == text)
        #expect(reference.itemDescription == description)
        #expect(reference.account == id.uuidString)
        #expect(
            reference.service.rawValue
                == (proto == .s3 ? "org.crusell.cleanerfiles.s3-secret" : "org.crusell.cleanerfiles.password"))
    }

    @Test func missingPortAndUserAreEmptyFields() throws {
        #expect(
            try binding(.connection(id, protocol: .sftp, host: "example.com", port: nil, user: nil))
                == "v1|sftp|example.com||")
        #expect(
            try binding(.connection(id, protocol: .sftp, host: "example.com", port: 22, user: nil))
                == "v1|sftp|example.com|22|")
    }

    @Test func onlyTheUserMayContainTheSeparator() throws {
        #expect(CredentialReference.connection(id, protocol: .sftp, host: "a|22", port: nil, user: "bob") == nil)
        #expect(
            try binding(.connection(id, protocol: .sftp, host: "example.com", port: 22, user: "a|b"))
                == "v1|sftp|example.com|22|a|b")
    }

    @Test func bindingsAreComparedAsBytes() throws {
        // The two forms of é are equal as String.
        let composed = CredentialReference.connection(
            id, protocol: .ftp, host: "example.com", port: 21, user: "ren\u{E9}")
        let decomposed = CredentialReference.connection(
            id, protocol: .ftp, host: "example.com", port: 21, user: "rene\u{301}")
        #expect(try #require(composed).binding != #require(decomposed).binding)
    }

    @Test(arguments: [
        ("/Users/example/.ssh/id_ed25519", "~/.ssh/id_ed25519"),
        ("~/.ssh/id_ed25519", "~/.ssh/id_ed25519"),
        ("/Users/example2/.ssh/id_ed25519", "/Users/example2/.ssh/id_ed25519"),
        ("/Users/example//.ssh/./keys/../id_ed25519", "~/.ssh/id_ed25519"),
        ("/Volumes/Keys/id_ed25519", "/Volumes/Keys/id_ed25519"),
    ])
    func passphraseReference(path: String, account: String) throws {
        for home in ["/Users/example", "/Users/example/"] {
            let reference = CredentialReference.keyPassphrase(path: path, home: home)
            #expect(reference.account == account)
            #expect(try binding(reference) == "v1|key|\(account)")
            #expect(reference.service.rawValue == "org.crusell.cleanerfiles.key-passphrase")
            #expect(reference.itemDescription == "SSH key passphrase")
        }
    }

    @Test func passphraseReferenceUsesTheHomeDirectoryOfTheUser() {
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/example").path
        #expect(CredentialReference.keyPassphrase(path: path).account == "~/.ssh/example")
    }
}
