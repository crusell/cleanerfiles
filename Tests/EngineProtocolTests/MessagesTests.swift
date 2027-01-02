import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

/// The envelope as an app or engine with another version writes it.
private struct OtherVersionMessage<Body: Encodable & Sendable>: Encodable, Sendable {
    var protocolVersion = 2
    var body: Body
}

/// An `EngineMessage` whose event this version does not know. A dictionary has the coding of `EngineEvent`: the
/// event name as the only key and the payload as its value.
private enum FutureEngineMessage<Payload: Codable & Sendable>: Codable, Sendable {
    case event([String: Payload])
}

/// `JobStateChange` as an engine with more states writes it.
private struct FutureJobStateChange: Codable, Sendable {
    var jobID = Samples.jobStateChange.jobID
    var state: String
    var pauseReason = Samples.jobStateChange.pauseReason
    var counters = Samples.jobStateChange.counters
    var changedDirectories = Samples.jobStateChange.changedDirectories
    var summary = Samples.jobStateChange.summary
    var rememberedChoices = Samples.jobStateChange.rememberedChoices
    var revision = Samples.jobStateChange.revision
    var showInQueue = Samples.jobStateChange.showInQueue
}

private func json(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func expectRoundTrip<Body: Codable & Equatable & Sendable>(_ body: Body) throws {
    let message = Message(body)
    for (encoder, decoded) in try roundTrips(message) {
        #expect(decoded == message, "\(encoder)")
        // `FileName` compares its raw bytes only; the encoded form also has the display text.
        #expect(try json(decoded) == json(message), "\(encoder)")
    }
}

/// The name of an enum value's case as the compiler wrote it.
private func caseName(_ value: Any) -> String {
    Mirror(reflecting: value).children.first?.label ?? String(describing: value)
}

private func expectCoverage<Value, Name: CaseIterable & RawRepresentable<String>>(
    _ samples: [Value], _ name: (Value) -> Name?
) {
    #expect(samples.map(caseName) == samples.map { name($0)?.rawValue })
    #expect(Set(samples.map(caseName)) == names(Name.self))
}

private func names<Name: CaseIterable & RawRepresentable<String>>(_: Name.Type) -> Set<String> {
    Set(Name.allCases.map(\.rawValue))
}

/// What a walk through everything a value holds found.
private struct Walk {
    var secrets: [String] = []
    /// Places the walk could not see into: an empty collection, a nil, or a type without children.
    var gaps: [String] = []

    init(_ root: Any) {
        visit(root, path: String(describing: type(of: root)))
    }

    private mutating func visit(_ value: Any, path: String) {
        if value is Secret {
            secrets.append(path)
            return
        }
        if value is String || value is Data || value is Date || value is UUID || value is Bool || value is any Numeric {
            return
        }
        let mirror = Mirror(reflecting: value)
        if mirror.children.isEmpty && mirror.displayStyle != .enum {
            gaps.append(path)
        }
        for (index, child) in mirror.children.enumerated() {
            visit(child.value, path: "\(path).\(child.label ?? String(index))")
        }
    }
}

@Suite(.serialized, .tags(.unit))
struct Unit_Engine_Messages {
    // MARK: Round trips

    @Test func theSamplesCoverEveryCase() {
        expectCoverage(Samples.requests, RequestName.init)
        expectCoverage(Samples.replies, ReplyName.init)
        expectCoverage(Samples.events, EventName.init)
        expectCoverage(Samples.engineRequests, EngineRequestName.init)
    }

    @Test func everyRequestRoundTrips() throws {
        for request in Samples.requests + Samples.sparseRequests {
            try expectRoundTrip(RequestMessage(id: Samples.id, request: request))
        }
    }

    @Test func everyReplyRoundTrips() throws {
        for reply in Samples.replies + Samples.sparseReplies {
            try expectRoundTrip(reply)
        }
    }

    @Test func everyEngineMessageRoundTrips() throws {
        for event in Samples.events + Samples.sparseEvents {
            try expectRoundTrip(EngineMessage.event(event))
        }
        for request in Samples.engineRequests {
            try expectRoundTrip(EngineMessage.request(id: Samples.id, request))
        }
    }

    @Test func aJobAndAStateChangeKeepTheirRevision() throws {
        let job = try #require(
            Samples.replies.lazy.compactMap { if case .jobs(let jobs) = $0 { jobs.first } else { nil } }.first)
        for (encoder, decoded) in try roundTrips(Message(job)) {
            #expect(decoded.body.revision == 42, "\(encoder)")
        }
        for (encoder, decoded) in try roundTrips(Message(Samples.jobStateChange)) {
            #expect(decoded.body.revision == 41, "\(encoder)")
        }
    }

    @Test func aJobFromAnEngineThatSendsNoSyncFoldersStillDecodes() throws {
        var job = try #require(
            Samples.replies.lazy.compactMap { if case .jobs(let jobs) = $0 { jobs.first } else { nil } }.first)
        #expect(job.syncFolders?.count == 2)
        let data = try JSONEncoder().encode(job)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "syncFolders") != nil)
        let decoded = try JSONDecoder().decode(Job.self, from: JSONSerialization.data(withJSONObject: object))
        job.syncFolders = nil
        #expect(decoded == job)
    }

    /// The check before a sync compares the folder with these.
    @Test func theContentsOfAFolderRoundTrip() throws {
        let page = try #require(
            Samples.replies.lazy.compactMap { if case .syncPlanPage(let page) = $0 { page } else { nil } }.first)
        let sample = try #require(page.entries.first?.contents)
        #expect(sample.excluded == 9)
        #expect(sample.newest != nil)
        for contents in [sample, SyncPlanEntry.Contents(items: 1)] {
            try expectRoundTrip(contents)
        }
    }

    @Test func everyTrustDecisionRoundTrips() throws {
        for decision in [HostKeyDecision.trust, .connectOnce, .replace, .cancel] {
            try expectRoundTrip(decision)
        }
        for decision in [CertificateDecision.accept, .cancel] {
            try expectRoundTrip(decision)
        }
    }

    @Test(arguments: [Data("canary-secret".utf8), Data([0, 0xFF, 0x0A]), Data()])
    func aSecretRoundTripsByteForByte(bytes: Data) throws {
        for (encoder, message) in try roundTrips(Message(CredentialReply.secret(Secret(bytes: bytes)))) {
            guard case .secret(let secret) = message.body else {
                Issue.record("\(encoder): the reply is not a secret")
                continue
            }
            #expect(secret.withUnsafeBytes { Data($0) } == bytes, "\(encoder)")
        }
    }

    @Test func aCancelledCredentialReplyRoundTrips() throws {
        for (encoder, message) in try roundTrips(Message(CredentialReply.cancelled)) {
            guard case .cancelled = message.body else {
                Issue.record("\(encoder): the reply is not cancelled")
                continue
            }
        }
    }

    // MARK: Protocol version

    @Test func aRequestOfAnotherVersionIsRejectedBeforeItsBodyIsRead() throws {
        let readable = OtherVersionMessage(body: RequestMessage(id: Samples.id, request: .listJobs))
        let results =
            try wireResults(of: readable, as: Message<RequestMessage>.self)
            + wireResults(of: OtherVersionMessage(body: "not a request"), as: Message<RequestMessage>.self)
        for (encoder, result) in results {
            #expect(throws: ProtocolVersionMismatch(expected: 1, received: 2), "\(encoder)") { try result.get() }
        }
    }

    @Test func aReplyOfAnotherVersionIsRejectedBeforeItsBodyIsRead() throws {
        let results =
            try wireResults(of: OtherVersionMessage(body: Reply.done), as: Message<Reply>.self)
            + wireResults(of: OtherVersionMessage(body: "not a reply"), as: Message<Reply>.self)
        for (encoder, result) in results {
            #expect(throws: ProtocolVersionMismatch(expected: 1, received: 2), "\(encoder)") { try result.get() }
        }
    }

    // MARK: Unknown events

    /// In a journal from before `destinationIsHeld` was there.
    @Test func anOlderJobSpecDecodes() throws {
        let spec = JobSpec(operation: .trash(targets: []), destinationIsHeld: true)
        var fields = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)) as? [String: Any])
        #expect(fields.removeValue(forKey: "destinationIsHeld") != nil)
        let old = try JSONDecoder().decode(JobSpec.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(old == JobSpec(operation: .trash(targets: [])))
    }

    @Test func anUnknownEventNameDecodesToUnknown() throws {
        let message = Message(FutureEngineMessage.event(["brandNew": 1]))
        for (encoder, result) in try wireResults(of: message, as: Message<EngineMessage>.self) {
            #expect(try result.get().body == .event(.unknown(name: "brandNew")), "\(encoder)")
        }
    }

    @Test(arguments: [
        ("paused", EngineEvent.jobStateChanged(Samples.jobStateChange)),
        ("hibernating", .unknown(name: "jobStateChanged")),
    ])
    func anUnknownNestedValueDecodesToUnknown(state: String, expected: EngineEvent) throws {
        let message = Message(FutureEngineMessage.event(["jobStateChanged": FutureJobStateChange(state: state)]))
        for (encoder, result) in try wireResults(of: message, as: Message<EngineMessage>.self) {
            #expect(try result.get().body == .event(expected), "\(encoder)")
        }
    }

    @Test(arguments: ["brandNew"] + EventName.allCases.map(\.rawValue))
    func unknownRoundTrips(name: String) throws {
        try expectRoundTrip(EngineMessage.event(.unknown(name: name)))
    }

    // MARK: The tables of architecture.md section 5, one test per row

    /// Names that are in the enums but not in the rows as first written. A new one must be listed here.
    private static let addedRequests: Set = [
        "hello", "cancelRequest", "removeFromCache", "removeJobs", "updateSettings",
    ]
    private static let addedEvents: Set = [
        "measureTreeProgress", "syncCompareProgress", "queueProblem", "certificatePinIsStale",
    ]

    @Test func theRequestsAreThoseOfTheFirstRow() {
        let row: Set = [
            "connect", "disconnect", "list", "stat", "capabilities", "submit", "pause", "resume", "cancel",
            "resolveConflict", "syncCompare", "fetchToCache", "openTerminalInfo", "measureTree", "listSSHConfigHosts",
            "listJobs", "jobItems", "retryFailed", "reorder", "syncPlanPage", "discardSyncPlan", "probeFullDiskAccess",
            "makeName", "listKnownHosts", "forgetKnownHost", "recentLog", "terminalOpened", "terminalClosed",
            "prepareShutdown",
        ]
        #expect(names(RequestName.self).subtracting(row) == Self.addedRequests)
        #expect(row.isSubset(of: names(RequestName.self)))
    }

    @Test func theEventsAreThoseOfTheSecondRow() throws {
        // The third row names `requestCancelled`.
        let row: Set = [
            "listingBatch", "jobProgress", "jobStateChanged", "connectionStateChanged", "conflictRaised", "logLine",
            "connectionNotice", "requestCancelled",
        ]
        #expect(names(EventName.self).subtracting(row) == Self.addedEvents)
        #expect(row.isSubset(of: names(EventName.self)))

        // The coding of events is written by hand, so the names on the wire are checked too.
        for event in Samples.events {
            #expect(try json(event).hasPrefix("{\"\(caseName(event))\":"))
        }
    }

    @Test func theEngineRequestsAreThoseOfTheThirdRow() {
        #expect(names(EngineRequestName.self) == ["needCredential", "confirmHostKey", "confirmCertificate"])
        #expect(names(EventName.self).contains("requestCancelled"))
    }

    // MARK: Secrets

    @Test func onlyTheCredentialReplyCanCarryASecret() {
        let messages: [Any] = Samples.requests + Samples.replies + Samples.events + Samples.engineRequests
        for message in messages {
            let walk = Walk(message)
            #expect(walk.secrets == [])
            #expect(walk.gaps == [])
        }
        #expect(Walk(CredentialReply.secret(Secret(bytes: [1]))).secrets == ["CredentialReply.secret"])
    }

    @Test func theWalkReportsWhatItCannotSee() {
        #expect(!Walk(Samples.sparseRequests[0]).gaps.isEmpty)
        #expect(!Walk(Samples.sparseEvents[1]).gaps.isEmpty)
    }

    @Test func aCredentialReplyDoesNotShowItsBytes() {
        let reply = CredentialReply.secret(Secret(bytes: Data("canary-secret".utf8)))
        var dumped = ""
        dump(Message(reply), to: &dumped)
        for text in [String(describing: reply), String(reflecting: reply), dumped] {
            #expect(!text.contains("canary"))
        }
    }
}
