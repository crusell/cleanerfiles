import AppKit
import Credentials
import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// A parent window that is never ordered in, with its state held here, and the sheets that the presenter puts on it.
@MainActor final class PromptScreen {
    let parent: NSWindow
    let other: NSWindow
    var isShown = true
    var hasOtherSheet = false
    var key: NSWindow?
    /// The sheet that is up.
    private(set) var sheet: NSPanel?
    private(set) var begun = 0
    private(set) var ended = 0
    /// Of the input guard.
    let clock = ManualClock()
    private(set) var copied: [String] = []

    init() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        parent = Self.window()
        other = Self.window()
        key = parent
    }

    private static func window() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 400), styleMask: .titled,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    var surroundings: PromptSheetPresenter.Surroundings {
        var surroundings = PromptSheetPresenter.Surroundings(window: { [weak self] in self?.parent })
        surroundings.isShown = { [unowned self] _ in isShown }
        surroundings.hasOtherSheet = { [unowned self] _ in hasOtherSheet }
        surroundings.keyWindow = { [unowned self] in key }
        surroundings.begin = { [unowned self] sheet, _ in
            #expect(self.sheet == nil, "One sheet at a time")
            self.sheet = sheet as? NSPanel
            begun += 1
        }
        surroundings.end = { [unowned self] sheet, _ in
            #expect(self.sheet === sheet)
            self.sheet = nil
            ended += 1
        }
        surroundings.copy = { [unowned self] in copied.append($0) }
        surroundings.clock = clock
        return surroundings
    }

    /// As AppKit tells of the parent.
    func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: parent)
    }

    func pressReturn() throws { try #require(sheet).pressReturn() }
    func pressEscape() throws { try #require(sheet).pressEscape() }

    func type(_ text: String) throws { try #require(sheet).type(text) }
}

/// What the engine asks. The end of the task is what `EngineClient` makes of a question that is void.
extension PromptCoordinator {
    func askHostKey(_ state: HostKeyState, of connection: ConnectionID) -> Task<HostKeyDecision, Never> {
        let request = HostKeyRequest(
            connection: connection, host: "web01.example.com", port: 22, keyType: "ED25519",
            fingerprint: "SHA256:offered", state: state)
        return Task.immediate { await self.confirmHostKey(request) }
    }

    /// nil: cancelled.
    func ask(_ kind: CredentialKind, of connection: ConnectionID) -> Task<String?, Never> {
        let request = CredentialRequest(kind: kind, fileSystem: .connection(connection), prompt: "Secret:")
        return Task.immediate {
            guard case .secret(let secret) = await self.needCredential(request) else { return nil }
            return secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        }
    }
}

/// A main window with its presenter over a queue of a fake engine.
@MainActor final class PromptFixture {
    let engine = FakeEngine()
    let screen = PromptScreen()
    let job = TransferSamples.job("a", .running, decisions: 1)
    let transfers: TransferQueueModel
    /// Of the limit for a background request.
    let clock = ManualClock()
    let prompts: PromptQueue
    let conflicts: ConflictModel
    let connections = ConnectionStates()
    let keychain = InMemoryKeychain()
    let coordinator: PromptCoordinator
    let windows: MainWindows
    let window: MainWindow
    var presenter: PromptSheetPresenter!

    init() async {
        transfers = await engine.model([job])
        prompts = PromptQueue(clock: clock)
        conflicts = ConflictModel(transfers: transfers, prompts: prompts)
        coordinator = PromptCoordinator(
            prompts: prompts, connections: connections, credentials: CredentialStore(keychain: keychain))
        coordinator.send = engine.engine.send
        let files = InMemoryFileSystem(id: .local)
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { _ in AsyncStream { $0.finish() } })
        windows = MainWindows(
            arguments: [], services: services, transfers: transfers, prompts: prompts, conflicts: conflicts,
            coordinator: coordinator
        ) { _ in }
        window = windows.window(UUID())
        window.didOpen()
        presenter = PromptSheetPresenter(source: .init(window), surroundings: screen.surroundings)
    }

    func question(_ item: JobItemID = 1, name: String = "a.txt", size: UInt64 = 10) -> Conflict {
        let entry = Entry(
            name: FileName(raw: Data(name.utf8)), kind: .file, size: size, modified: nil, isHidden: false,
            backendSpecific: [:])
        return Conflict(
            jobID: job.id, itemID: item, kind: .fileExists, source: entry, destination: entry, remaining: 0)
    }

    func raise(_ conflict: Conflict) {
        _ = transfers.receive(.conflictRaised(conflict))
    }

    var resolutions: [ConflictResolution] {
        engine.requests.compactMap { if case .resolveConflict(let resolution) = $0 { resolution } else { nil } }
    }

    // MARK: Connections

    let spec: ConnectionSpec = {
        var spec = ConnectionSpec(name: "Example", protocol: .sftp, host: "web01.example.com")
        spec.user = "demo"
        return spec
    }()

    /// The app has asked for the connection, and the engine is connecting.
    func connect(from origin: PromptOrigin) async throws {
        try await coordinator.connect(spec, isSaved: true, origin: origin)
        report(.connecting)
    }

    func report(_ state: ConnectionState) { _ = connections.change(spec.id, to: state) }

    /// The engine asks. The end of the task is what `EngineClient` makes of a question that is void.
    func askHostKey(_ state: HostKeyState = .unknown) -> Task<HostKeyDecision, Never> {
        coordinator.askHostKey(state, of: spec.id)
    }

    /// nil: cancelled.
    func askPassword() -> Task<String?, Never> { coordinator.ask(.password, of: spec.id) }

    /// Only their number, so that no failure shows what is in them.
    var storedItems: Int { keychain.items.count }

    var connects: Int {
        engine.requests.count { if case .connect(spec, _) = $0 { true } else { false } }
    }

    /// Lets the limit of the background request pass.
    func passLimit() async {
        await clock.waitForSleeper()
        clock.advance(by: .seconds(120))
    }

    /// Lets the time of the input guard pass, and presses until the sheet takes it: its view follows the guard a moment
    /// later.
    func passGuard(thenPress press: () throws -> Void) async throws {
        await screen.clock.waitForSleeper()
        screen.clock.advance(by: InputGuard.delay)
        try await pressUntilTaken(press)
    }

    func pressUntilTaken(_ press: () throws -> Void) async throws {
        let ended = screen.ended
        try await wait("The sheet takes the key") {
            if screen.ended == ended, screen.sheet != nil { try? press() }
            return screen.ended > ended
        }
    }

    /// Lets what is under way happen, before something is expected not to have happened.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PromptSheets {
    @Test("A question opens one sheet, an answer closes it and is sent once, and the next one gets a new sheet")
    func answering() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        #expect(screen.sheet == nil)
        fixture.raise(fixture.question(1))
        try await wait("A sheet") { screen.sheet != nil }
        let first = screen.sheet
        fixture.raise(fixture.question(2, name: "b.txt"))
        try await fixture.settle()
        #expect(screen.begun == 1 && screen.sheet === first)
        try screen.pressReturn()
        try await wait("The next sheet") { screen.begun == 2 }
        #expect(screen.ended == 1 && screen.sheet !== first)
        #expect(fixture.resolutions.map(\.itemID) == [1])
        #expect(fixture.presenter.shown?.itemID == 2)
        try screen.pressReturn()
        try await wait("No sheet") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 2 && fixture.resolutions.map(\.itemID) == [1, 2])
    }

    @Test("A newer question for the same item updates the open sheet, also after an answer that was out of date")
    func replaced() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        fixture.raise(fixture.question())
        try await wait("A sheet") { screen.sheet != nil }
        let sheet = screen.sheet
        fixture.raise(fixture.question(size: 20))
        try await wait("The new question") { fixture.presenter.shown == fixture.question(size: 20) }
        #expect(screen.sheet === sheet && screen.begun == 1)
        // The answer is under way when the next question arrives.
        try screen.pressReturn()
        fixture.raise(fixture.question(size: 30))
        try await wait("The newest question") { fixture.presenter.shown == fixture.question(size: 30) }
        #expect(screen.sheet === sheet && fixture.resolutions.isEmpty)
        try screen.pressReturn()
        try await wait("No sheet") { screen.sheet == nil }
        try await wait("One answer") { fixture.resolutions.count == 1 }
    }

    @Test("The sheet waits while another sheet is attached or the window is hidden, and comes afterwards")
    func waiting() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        screen.hasOtherSheet = true
        fixture.raise(fixture.question())
        try await fixture.settle()
        #expect(screen.begun == 0)
        screen.hasOtherSheet = false
        screen.post(NSWindow.didEndSheetNotification)
        try await wait("After the other sheet") { screen.sheet != nil }

        // Quit When Transfers Finish orders the window out.
        screen.isShown = false
        screen.post(NSWindow.didChangeOcclusionStateNotification)
        try await wait("Gone with its window") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 1 && fixture.resolutions.isEmpty)
        screen.isShown = true
        screen.post(NSWindow.didDeminiaturizeNotification)
        try await wait("Back with its window") { screen.sheet != nil }
        #expect(screen.begun == 2 && fixture.resolutions.isEmpty)
    }

    @Test("It is presented when the parent is key or no window is, else when the parent becomes key")
    func keyWindow() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        screen.key = nil
        fixture.raise(fixture.question(1))
        try await wait("No window is key") { screen.sheet != nil }
        // It stays when another window becomes key.
        screen.key = screen.other
        screen.post(NSWindow.didChangeOcclusionStateNotification)
        try await fixture.settle()
        #expect(screen.ended == 0)

        fixture.raise(fixture.question(2))
        try screen.pressReturn()
        try await wait("The first one is answered") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 1, "Another window is key")
        screen.key = screen.parent
        screen.post(NSWindow.didBecomeKeyNotification)
        try await wait("The parent is key") { screen.sheet != nil }
        #expect(screen.begun == 2)
    }

    @Test("Loss of the engine closes the sheet without an answer")
    func engineLost() async throws {
        let fixture = await PromptFixture()
        fixture.raise(fixture.question())
        try await wait("A sheet") { fixture.screen.sheet != nil }
        fixture.transfers.engineChanged(to: .interrupted)
        try await wait("No sheet") { fixture.screen.sheet == nil }
        try await fixture.settle()
        #expect(fixture.resolutions.isEmpty)
    }

    @Test("Escape puts the question aside, and Resolve brings it back")
    func later() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        fixture.raise(fixture.question())
        try await wait("A sheet") { screen.sheet != nil }
        try screen.pressEscape()
        try await wait("Put aside") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 1 && fixture.resolutions.isEmpty)
        fixture.conflicts.resolve(fixture.job.id, in: fixture.window.model.id)
        try await wait("Back") { screen.sheet != nil }
        #expect(screen.begun == 2 && fixture.resolutions.isEmpty)
    }

    @Test("Once the quit cannot be cancelled no sheet opens, and nor after the presenter is taken down")
    func over() async throws {
        let fixture = await PromptFixture()
        fixture.raise(fixture.question())
        try await wait("A sheet") { fixture.screen.sheet != nil }
        fixture.prompts.cancelAll()
        try await wait("No sheet") { fixture.screen.sheet == nil }
        fixture.raise(fixture.question(2))
        try await fixture.settle()
        #expect(fixture.screen.begun == 1 && fixture.resolutions.isEmpty)

        let other = await PromptFixture()
        other.raise(other.question())
        try await wait("A sheet") { other.screen.sheet != nil }
        other.presenter.takeDown()
        #expect(other.screen.sheet == nil)
        other.screen.post(NSWindow.didBecomeKeyNotification)
        try await other.settle()
        #expect(other.screen.begun == 1 && other.resolutions.isEmpty)
    }

    @Test("The sheet can be key but not main, and holds up neither a quit nor a hidden app")
    func panel() async throws {
        let fixture = await PromptFixture()
        fixture.raise(fixture.question())
        try await wait("A sheet") { fixture.screen.sheet != nil }
        let sheet = try #require(fixture.screen.sheet)
        #expect(sheet.canBecomeKey)
        #expect(!sheet.canBecomeMain)
        #expect(!sheet.preventsApplicationTerminationWhenModal)
        #expect(!sheet.hidesOnDeactivate)
        #expect(!sheet.isVisible && !fixture.screen.parent.isVisible)
        // As it opens, before anything has laid it out.
        #expect(sheet.frame.width == ConflictSheet.contentWidth + 40 && sheet.frame.height > 100)
    }

    enum Kind: CaseIterable {
        case conflict, password, rejectedPassword, passphrase, code, s3Keys, hostKey, changedHostKey, certificate,
            unencrypted

        @MainActor func content(_ fixture: PromptFixture) -> Prompt.Content {
            let spec = fixture.spec
            func credential(_ kind: CredentialKind, _ note: CredentialQuestion.Note? = nil) -> Prompt.Content {
                let request = CredentialRequest(kind: kind, fileSystem: .connection(spec.id), prompt: "Code:")
                return .request(
                    .credential(
                        CredentialQuestion(request: request, connection: spec, offersRemember: true, note: note)))
            }
            func hostKey(_ state: HostKeyState) -> Prompt.Content {
                .request(
                    .hostKey(
                        HostKeyRequest(
                            connection: spec.id, host: spec.host, port: 22, keyType: "ED25519",
                            fingerprint: "SHA256:" + String(repeating: "a", count: 43), state: state)))
            }
            switch self {
            case .conflict: return .conflict(fixture.question())
            case .password: return credential(.password)
            case .rejectedPassword: return credential(.password, .rejected)
            case .passphrase: return credential(.keyPassphrase)
            case .code: return credential(.oneTimeCode)
            case .s3Keys: return credential(.s3SecretKey)
            case .hostKey: return hostKey(.unknown)
            case .changedHostKey:
                return hostKey(
                    .changed(
                        TrustedHostKey(
                            fingerprint: "SHA256:" + String(repeating: "b", count: 43), trustedAt: .distantPast,
                            file: "known_hosts", line: 1, isReplaceable: true)))
            case .certificate:
                let certificate = CertificateSummary(
                    subject: spec.host, issuer: "Example CA", notBefore: .distantPast, notAfter: .distantFuture,
                    sha256: Data(repeating: 7, count: 32))
                return .request(
                    .certificate(
                        CertificateRequest(
                            connection: spec.id, host: spec.host, port: 990, chain: [certificate],
                            problem: .untrustedIssuer)))
            case .unencrypted: return .request(.unencrypted(spec, isSaved: true))
            }
        }
    }

    /// In the app, AppKit resizes a sheet of 200.4 points between 200 and 201 without an end, and then ends the app. An
    /// offscreen window of a test does not do that, so this looks at the size that causes it.
    @Test("A sheet asks for a size in whole points", arguments: Kind.allCases)
    func wholePoints(_ kind: Kind) async throws {
        let fixture = await PromptFixture()
        let screen = PromptScreen()
        let question = PromptSheetPresenter.Question(prompt: Prompt(id: .request(1), content: kind.content(fixture)))
        let presenter = PromptSheetPresenter(
            source: .init(question: { question }, answer: { _, _ in }, conflicts: { fixture.conflicts }),
            surroundings: screen.surroundings)
        let controller = try #require(screen.sheet?.contentViewController)
        controller.view.layoutSubtreeIfNeeded()
        let size = controller.preferredContentSize
        #expect(size.width > 0 && size.height > 100)
        #expect(size.width == size.width.rounded() && size.height == size.height.rounded(), "\(size)")
        presenter.takeDown()
    }

    @Test("Attention is asked for once each time a question has no window")
    func attention() async throws {
        let fixture = await PromptFixture()
        var requests = 0
        let attention = PromptAttention(conflicts: fixture.conflicts) { requests += 1 }
        fixture.raise(fixture.question(1))
        try await fixture.settle()
        #expect(requests == 0, "A window is open")
        fixture.window.willClose()
        try await wait("Asked") { requests == 1 }
        fixture.raise(fixture.question(2))
        try await fixture.settle()
        #expect(requests == 1)
        _ = attention
    }

    @Test("A certificate question appears on its window, closes when it is void and is answered once")
    func certificate() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        let certificate = CertificateSummary(
            subject: "web01.example.com", issuer: "Example CA", notBefore: .distantPast, notAfter: .distantFuture,
            sha256: Data(repeating: 7, count: 32))
        let request = CertificateRequest(
            connection: fixture.spec.id, host: fixture.spec.host, port: 990, chain: [certificate],
            problem: .untrustedIssuer)
        func ask() -> Task<String, Never> {
            let origin = PromptOrigin.window(fixture.window.model.id)
            return Task.immediate { [prompts = fixture.prompts] in
                switch await prompts.ask(.certificate(request), origin: origin) {
                case .certificate(.accept): "accept"
                case .cancel: "cancel"
                default: "other"
                }
            }
        }

        let void = ask()
        try await wait("A sheet") { screen.sheet != nil }
        #expect(screen.sheet?.frame.width == CertificateSheet.contentWidth + 40)
        void.cancel()
        try await wait("No sheet") { screen.sheet == nil }
        #expect(await void.value == "cancel")

        let cancelled = ask()
        try await wait("A second sheet") { screen.sheet != nil }
        try screen.pressReturn()
        try await fixture.settle()
        #expect(screen.sheet != nil && !fixture.prompts.waiting.isEmpty)
        try await fixture.passGuard(thenPress: screen.pressReturn)
        #expect(await cancelled.value == "cancel")

        let accepted = ask()
        try await wait("A third sheet") { screen.sheet != nil }
        try await fixture.passGuard {
            try #require(screen.sheet).elements.press(button: "Continue")
        }
        #expect(await accepted.value == "accept")
        try await fixture.settle()
        #expect(screen.begun == 3 && screen.ended == 3 && fixture.prompts.waiting.isEmpty)
    }

    // MARK: - Requests of a connection

    private static let changed = HostKeyState.changed(
        TrustedHostKey(
            fingerprint: "SHA256:trusted", trustedAt: nil, file: "/home/x/known_hosts", line: 1, isReplaceable: true))

    @Test("A foreground host-key request opens one sheet, on its own window only")
    func ownWindow() async throws {
        let fixture = await PromptFixture()
        let otherWindow = fixture.windows.window(UUID())
        otherWindow.didOpen()
        let otherScreen = PromptScreen()
        // No window is key, so that only the origin decides.
        fixture.screen.key = nil
        otherScreen.key = nil
        let otherPresenter = PromptSheetPresenter(source: .init(otherWindow), surroundings: otherScreen.surroundings)
        try await fixture.connect(from: .window(otherWindow.model.id))
        let decision = fixture.askHostKey()
        try await wait("A sheet") { otherScreen.sheet != nil }
        try await fixture.settle()
        #expect(otherScreen.begun == 1 && fixture.screen.begun == 0)
        #expect(otherScreen.sheet?.isVisible == false)
        decision.cancel()
        try await wait("No sheet") { otherScreen.sheet == nil }
        otherPresenter.takeDown()
    }

    @Test("Return answers nothing for 0.75 s after the sheet has begun, and then trusts")
    func hostKeyGuard() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        try await fixture.connect(from: .window(fixture.window.model.id))
        let decision = fixture.askHostKey()
        try await wait("A sheet") { screen.sheet != nil }
        #expect(screen.sheet?.frame.width == HostKeySheet.contentWidth + 40)
        await screen.clock.waitForSleeper()
        #expect(screen.clock.sleeps == [InputGuard.delay])
        screen.clock.advance(by: .milliseconds(749))
        try await fixture.settle()
        try screen.pressReturn()
        try await fixture.settle()
        #expect(screen.sheet != nil && !fixture.prompts.waiting.isEmpty)
        screen.clock.advance(by: .milliseconds(1))
        try await fixture.pressUntilTaken(screen.pressReturn)
        #expect(await decision.value == .trust)
        #expect(screen.begun == 1 && screen.copied.isEmpty)
    }

    @Test("A changed key answers cancel for Return and for Escape", arguments: [true, false])
    func changedKey(isReturn: Bool) async throws {
        let fixture = await PromptFixture()
        try await fixture.connect(from: .window(fixture.window.model.id))
        let decision = fixture.askHostKey(Self.changed)
        try await wait("A sheet") { fixture.screen.sheet != nil }
        try await fixture.passGuard {
            if isReturn { try fixture.screen.pressReturn() } else { try fixture.screen.pressEscape() }
        }
        #expect(await decision.value == .cancel)
    }

    @Test("Another host-key question gets a new sheet, whose guard starts again")
    func nextHostKey() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        try await fixture.connect(from: .window(fixture.window.model.id))
        let first = fixture.askHostKey()
        try await wait("A sheet") { screen.sheet != nil }
        let sheet = screen.sheet
        await screen.clock.waitForSleeper()
        screen.clock.advance(by: InputGuard.delay)
        let second = fixture.askHostKey(Self.changed)
        first.cancel()
        try await wait("Another sheet") { screen.begun == 2 && screen.sheet != nil }
        #expect(screen.sheet !== sheet)
        try screen.pressReturn()
        try await fixture.settle()
        #expect(fixture.prompts.waiting.count == 1, "The new guard is closed")
        second.cancel()
        #expect(await second.value == .cancel)
    }

    @Test("A typed password reaches the engine, and is stored once connected")
    func password() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        try await fixture.connect(from: .window(fixture.window.model.id))
        let reply = fixture.askPassword()
        try await wait("A sheet") { screen.sheet != nil }
        #expect(screen.sheet?.frame.width == CredentialSheet.contentWidth + 40)
        let sheet = screen.sheet
        try screen.type("correct horse")
        try await fixture.pressUntilTaken(screen.pressReturn)
        // Not in an expectation, whose message would show it.
        let isRight = await reply.value == "correct horse"
        #expect(isRight)
        let isEmptied = sheet?.secureField?.stringValue.isEmpty ?? true
        #expect(isEmptied)
        #expect(fixture.storedItems == 0)
        fixture.report(.connected)
        try await wait("Stored") { fixture.storedItems == 1 }
    }

    enum End: CaseIterable { case void, windowClosed, engineLost }

    @Test(
        "A void question, a closed window and a lost engine close the sheet, and nothing is stored",
        arguments: End.allCases)
    func ending(_ end: End) async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        try await fixture.connect(from: .window(fixture.window.model.id))
        let reply = fixture.askPassword()
        try await wait("A sheet") { screen.sheet != nil }
        let sheet = screen.sheet
        try screen.type("half a secret")
        switch end {
        case .void: reply.cancel()
        case .windowClosed:
            fixture.window.willClose()
            fixture.presenter.takeDown()
        case .engineLost:
            EngineEventRouter(connections: fixture.connections) { [] }.receive(.status(.interrupted))
            reply.cancel()
        }
        try await wait("No sheet") { screen.sheet == nil }
        let isEmptied = sheet?.secureField?.stringValue.isEmpty ?? true
        #expect(isEmptied, "The text went with the sheet")
        if end == .windowClosed {
            #expect(fixture.coordinator.needsAttention(fixture.spec.id), "It waits for Review now")
            reply.cancel()
        }
        let isCancelled = await reply.value == nil
        #expect(isCancelled)
        try await fixture.settle()
        #expect(fixture.storedItems == 0 && screen.begun == 1)
    }

    @Test("A request waits for another sheet and for its window to be key")
    func requestWaits() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        screen.hasOtherSheet = true
        try await fixture.connect(from: .window(fixture.window.model.id))
        let decision = fixture.askHostKey()
        try await fixture.settle()
        #expect(screen.begun == 0)
        screen.hasOtherSheet = false
        screen.key = screen.other
        screen.post(NSWindow.didEndSheetNotification)
        try await fixture.settle()
        #expect(screen.begun == 0 && screen.clock.sleeperCount == 0, "Another window is key")
        screen.key = screen.parent
        screen.post(NSWindow.didBecomeKeyNotification)
        try await wait("A sheet") { screen.sheet != nil }
        decision.cancel()
        #expect(await decision.value == .cancel)
    }

    @Test("A conflict sheet stays when a request arrives, whose sheet comes after it")
    func afterConflict() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        fixture.raise(fixture.question())
        try await wait("A sheet") { screen.sheet != nil }
        let sheet = screen.sheet
        try await fixture.connect(from: .window(fixture.window.model.id))
        let reply = fixture.askPassword()
        try await fixture.settle()
        #expect(screen.sheet === sheet && screen.begun == 1)
        try screen.pressReturn()
        try await wait("The next sheet") { screen.begun == 2 }
        #expect(fixture.presenter.shown == nil && screen.sheet?.secureField != nil)
        try screen.pressEscape()
        let isCancelled = await reply.value == nil
        #expect(isCancelled)
    }

    @Test("A background request raises no sheet; Review shows it, and connects again after the limit")
    func background() async throws {
        let fixture = await PromptFixture()
        let (screen, coordinator, connection) = (fixture.screen, fixture.coordinator, fixture.spec.id)
        try await fixture.connect(from: .background)
        let first = fixture.askHostKey()
        try await wait("Attention") { coordinator.needsAttention(connection) }
        try await fixture.settle()
        #expect(screen.begun == 0)
        coordinator.review(connection, in: fixture.window.model.id)
        try await wait("The sheet") { screen.sheet != nil }
        #expect(!coordinator.needsAttention && fixture.connects == 1)
        try await fixture.passGuard { try screen.pressEscape() }
        #expect(await first.value == .cancel)

        fixture.report(.disconnected(.failed(.hostKeyRejected)))
        try await fixture.connect(from: .background)
        let second = fixture.askHostKey()
        try await wait("Attention") { coordinator.needsAttention }
        await fixture.passLimit()
        #expect(await second.value == .cancel)
        fixture.report(.disconnected(.failed(.hostKeyRejected)))
        #expect(coordinator.needsAttention(connection) && screen.begun == 1 && fixture.connects == 2)
        coordinator.review(connection, in: fixture.window.model.id)
        try await wait("A new connect") { fixture.connects == 3 }
        let third = fixture.askHostKey()
        try await wait("Its question comes to the window") { screen.begun == 2 }
        third.cancel()
        #expect(await third.value == .cancel)
    }
}
