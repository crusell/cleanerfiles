#if os(macOS)
    import Diagnostics
    import Foundation
    import Security
    import TestSupport
    import Testing

    @testable import SSHTransport

    private let answered = ToolRun(status: 0, output: Data("s3cret\n".utf8))

    private func bundledTool() throws -> URL {
        try #require(DebugBundle.url).appending(path: "Contents/Helpers/cfm-askpass")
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

    /// Our own signed `cfm-askpass` is answered only as a descendant of the attempt's `ssh`, because everybody can run it
    /// (docs/security.md section 5.6). This does not depend on the signature, so an ad hoc bundle will do.
    @Suite(.needsDebugBundle, .timeLimit(.minutes(1)))
    struct XPC_Engine_AskpassGroup {
        @Test func theBundledToolIsAnsweredOnlyInTheGroup() async throws {
            let bundled = try bundledTool()
            var peerCheck = AskpassPeerCheck.none
            if !DebugBundle.isSignedAdHoc {
                let team = try #require(try team(of: bundled))
                peerCheck = AskpassPeerCheck(team: team)
            }
            let folder = try Folder()
            let prompts = Recorder<AskpassPrompt>()
            let server = try AskpassServer(runtimeDirectory: folder.path, peerCheck: peerCheck) { prompt in
                prompts.append(prompt)
                return Secret(bytes: Array("s3cret".utf8))
            }
            defer { server.close() }

            let ssh = try ChildProcess(["/bin/sleep", "60"], environment: [:], input: .null, output: .null)
            defer { ssh.terminate() }
            try server.admitGroup(\.self) { ssh.pid }
            #expect(try await tool(["password: "], askpassEnvironment(server), program: bundled) == .refused)
            #expect(prompts.values.isEmpty)

            #expect(try await askpass("password: ", server, program: bundled) == answered)
            #expect(prompts.values.count == 1)
        }
    }

    /// Only the bundled `cfm-askpass` may ask, also when the token and the process group are right (docs/security.md
    /// section 5.6).
    @Suite(
        .needsDebugBundle,
        .disabled(if: DebugBundle.isSignedAdHoc, "an ad hoc bundle has no team that could be checked"),
        .timeLimit(.minutes(1)))
    struct XPC_Engine_AskpassPeer {
        @Test func onlyTheBundledToolIsAnswered() async throws {
            let folder = try Folder()
            let bundled = try bundledTool()
            let team = try #require(try team(of: bundled))
            let server = try AskpassServer(runtimeDirectory: folder.path, peerCheck: AskpassPeerCheck(team: team)) {
                _ in
                Secret(bytes: Array("s3cret".utf8))
            }
            defer { server.close() }

            #expect(try await askpass("password: ", server, program: bundled) == answered)

            // The same program with the same identifier, but signed by nobody.
            let copy = URL(filePath: folder.path).appending(path: "cfm-askpass")
            try FileManager.default.copyItem(at: bundled, to: copy)
            #expect(try await askpass("password: ", server, program: copy) == answered, "The copy is still signed")
            let signing = try await tool(
                ["--force", "--sign", "-", "--identifier", "org.crusell.cleanerfiles.askpass", copy.path], [:],
                program: URL(filePath: "/usr/bin/codesign"))
            try #require(signing.status == 0)
            #expect(try await askpass("password: ", server, program: copy) == .refused)

            // Another team asks for another certificate.
            let other = try AskpassServer(
                runtimeDirectory: folder.path, peerCheck: AskpassPeerCheck(team: "AAAAAAAAAA")
            ) { _ in Secret(bytes: Array("s3cret".utf8)) }
            defer { other.close() }
            #expect(try await askpass("password: ", other, program: bundled) == .refused)
        }

        /// The other programs of the bundle are signed by the same team.
        @Test func anotherProgramOfTheTeamDoesNotMeetTheRequirement() throws {
            let contents = try #require(DebugBundle.url).appending(path: "Contents")
            let helper = try bundledTool()
            let ourTeam = try #require(try team(of: helper))
            let requirement = try #require(AskpassPeerCheck.requirement(team: ourTeam))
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
                #expect(try team(of: program) == ourTeam)
                #expect(try !meets(program), "\(name)")
            }
        }
    }
#endif
