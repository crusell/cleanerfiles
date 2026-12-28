import Foundation
import VFS

/// What the engine sends on its own initiative.
public enum EngineMessage: Codable, Sendable, Equatable {
    case event(EngineEvent)
    case request(id: RequestID, EngineRequest)
}

/// The app must answer each of these with the reply type that `Message` names.
public enum EngineRequest: Codable, Sendable, Equatable {
    case needCredential(CredentialRequest)
    case confirmHostKey(HostKeyRequest)
    case confirmCertificate(CertificateRequest)
}

public struct ListingBatch: Codable, Sendable, Equatable {
    public var requestID: RequestID
    public var entries: [Entry]

    public init(requestID: RequestID, entries: [Entry]) {
        self.requestID = requestID
        self.entries = entries
    }
}

public struct MeasureTreeProgress: Codable, Sendable, Equatable {
    public var requestID: RequestID
    public var size: TreeSize

    public init(requestID: RequestID, size: TreeSize) {
        self.requestID = requestID
        self.size = size
    }
}

/// A problem of the whole queue (transfers.md sections 13 and 14.3).
public enum QueueProblem: Codable, Sendable, Equatable {
    /// The journal could not be read. It was set aside at this path and the queue started empty.
    case journalReplaced(oldJournal: String)
    case journalUnavailable(VFSError)
    case cacheUnavailable(VFSError)
}

public enum EngineEvent: Sendable, Equatable {
    case listingBatch(ListingBatch)
    case jobProgress(JobProgress)
    case jobStateChanged(JobStateChange)
    case connectionStateChanged(ConnectionStateChange)
    case conflictRaised(Conflict)
    case logLine(LogLine)
    case connectionNotice(ConnectionNotice)
    case requestCancelled(RequestID)  // a pending `EngineRequest` is void
    case measureTreeProgress(MeasureTreeProgress)
    case syncCompareProgress(SyncCompareProgress)
    case queueProblem(QueueProblem)
    case certificatePinIsStale(ConnectionID)  // the certificate is valid again, so the app deletes the pin
    /// An event that this version cannot read, so that a stale engine during development cannot crash the app.
    case unknown(name: String)
}

/// Written by hand, because synthesised coding throws for an unknown case. An event is one key, its case name,
/// with the payload as the value.
extension EngineEvent: Codable {
    /// The events this version can read. `unknown` is not one of them.
    private enum Name: String, CaseIterable {
        case listingBatch, jobProgress, jobStateChanged, connectionStateChanged, conflictRaised, logLine
        case connectionNotice, requestCancelled, measureTreeProgress, syncCompareProgress, queueProblem
        case certificatePinIsStale
    }

    /// Holds any name, also one that is not in `Name`.
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) { self.stringValue = stringValue }
        init(_ name: Name) { stringValue = name.rawValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "An event without a name"))
        }
        func payload<Payload: Decodable>() throws -> Payload {
            try container.decode(Payload.self, forKey: key)
        }
        do {
            switch Name(rawValue: key.stringValue) {
            case .listingBatch: self = .listingBatch(try payload())
            case .jobProgress: self = .jobProgress(try payload())
            case .jobStateChanged: self = .jobStateChanged(try payload())
            case .connectionStateChanged: self = .connectionStateChanged(try payload())
            case .conflictRaised: self = .conflictRaised(try payload())
            case .logLine: self = .logLine(try payload())
            case .connectionNotice: self = .connectionNotice(try payload())
            case .requestCancelled: self = .requestCancelled(try payload())
            case .measureTreeProgress: self = .measureTreeProgress(try payload())
            case .syncCompareProgress: self = .syncCompareProgress(try payload())
            case .queueProblem: self = .queueProblem(try payload())
            case .certificatePinIsStale: self = .certificatePinIsStale(try payload())
            case nil: self = .unknown(name: key.stringValue)
            }
        } catch {
            // For example a new value of a nested enum such as `JobState`.
            self = .unknown(name: key.stringValue)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .listingBatch(let payload): try container.encode(payload, forKey: Key(.listingBatch))
        case .jobProgress(let payload): try container.encode(payload, forKey: Key(.jobProgress))
        case .jobStateChanged(let payload): try container.encode(payload, forKey: Key(.jobStateChanged))
        case .connectionStateChanged(let payload): try container.encode(payload, forKey: Key(.connectionStateChanged))
        case .conflictRaised(let payload): try container.encode(payload, forKey: Key(.conflictRaised))
        case .logLine(let payload): try container.encode(payload, forKey: Key(.logLine))
        case .connectionNotice(let payload): try container.encode(payload, forKey: Key(.connectionNotice))
        case .requestCancelled(let payload): try container.encode(payload, forKey: Key(.requestCancelled))
        case .measureTreeProgress(let payload): try container.encode(payload, forKey: Key(.measureTreeProgress))
        case .syncCompareProgress(let payload): try container.encode(payload, forKey: Key(.syncCompareProgress))
        case .queueProblem(let payload): try container.encode(payload, forKey: Key(.queueProblem))
        case .certificatePinIsStale(let payload): try container.encode(payload, forKey: Key(.certificatePinIsStale))
        case .unknown(let name):
            // No real payload decodes from an empty container, so this reads back as `unknown` whatever the name.
            _ = container.nestedContainer(keyedBy: Key.self, forKey: Key(stringValue: name))
        }
    }
}
