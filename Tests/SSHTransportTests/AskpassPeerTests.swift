#if os(macOS)
    import Diagnostics
    import Foundation
    import Security
    import TestSupport
    import Testing

    @testable import SSHTransport

    /// Only the bundled `cfm-askpass` may ask, also when the token is right (docs/security.md section 5.6).
    @Suite(
        .needsDebugBundle,
        .disabled(if: DebugBundle.isSignedAdHoc, "an ad hoc bundle has no team that could be checked"),
        .timeLimit(.minutes(1)))
    struct XPC_Engine_AskpassPeer {
        @Test func onlyTheBundledToolIsAnswered() async throws {
            let folder = try Folder()
            let bundled = try #require(DebugBundle.url).appending(path: "Contents/Helpers/cfm-askpass")
            let team = try #require(try team(of: bundled))
            let server = try AskpassServer(runtimeDirectory: folder.path, peerCheck: AskpassPeerCheck(team: team)) {
                _ in
                Secret(bytes: Array("s3cret".utf8))
            }
            defer { server.close() }
            let environment = ["CFM_ASKPASS_SOCKET": server.socketPath, "CFM_ASKPASS_TOKEN": server.token]

            let answered = ToolRun(status: 0, output: Data("s3cret\n".utf8))
            #expect(try await tool(["password: "], environment, program: bundled) == answered)

            // The same program with the same identifier, but signed by nobody.
            let copy = URL(filePath: folder.path).appending(path: "cfm-askpass")
            try FileManager.default.copyItem(at: bundled, to: copy)
            #expect(try await tool(["password: "], environment, program: copy) == answered, "The copy is still signed")
            let codesign = try Process.run(
                URL(filePath: "/usr/bin/codesign"),
                arguments: ["--force", "--sign", "-", "--identifier", "org.crusell.cleanerfiles.askpass", copy.path])
            codesign.waitUntilExit()
            try #require(codesign.terminationStatus == 0)
            #expect(try await tool(["password: "], environment, program: copy) == .refused)

            // Another team asks for another certificate.
            let other = try AskpassServer(
                runtimeDirectory: folder.path, peerCheck: AskpassPeerCheck(team: "AAAAAAAAAA")
            ) { _ in Secret(bytes: Array("s3cret".utf8)) }
            defer { other.close() }
            let otherEnvironment = ["CFM_ASKPASS_SOCKET": other.socketPath, "CFM_ASKPASS_TOKEN": other.token]
            #expect(try await tool(["password: "], otherEnvironment, program: bundled) == .refused)
        }

        /// The other programs of the bundle are signed by the same team.
        @Test func anotherProgramOfTheTeamDoesNotMeetTheRequirement() throws {
            let contents = try #require(DebugBundle.url).appending(path: "Contents")
            let helper = contents.appending(path: "Helpers/cfm-askpass")
            let team = try #require(try team(of: helper))
            let requirement = try #require(AskpassPeerCheck.requirement(team: team))
            func meets(_ program: URL) throws -> Bool {
                SecStaticCodeCheckValidity(try staticCode(program), [], requirement.value) == errSecSuccess
            }
            #expect(try meets(helper))
            // Without the anchor, anybody could make a certificate that names our team.
            var text: CFString?
            #expect(SecRequirementCopyString(requirement.value, [], &text) == errSecSuccess)
            #expect((text as String?)?.contains("anchor apple generic") == true)
            for name in ["CleanerFiles", "EngineProbe"] {
                let program = contents.appending(path: "MacOS/\(name)")
                #expect(try self.team(of: program) == team)
                #expect(try !meets(program), "\(name)")
            }
        }

        private func staticCode(_ program: URL) throws -> SecStaticCode {
            var code: SecStaticCode?
            #expect(SecStaticCodeCreateWithPath(program as CFURL, [], &code) == errSecSuccess)
            return try #require(code)
        }

        private func team(of program: URL) throws -> String? {
            var information: CFDictionary?
            let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
            #expect(SecCodeCopySigningInformation(try staticCode(program), flags, &information) == errSecSuccess)
            return (information as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
        }
    }
#endif
