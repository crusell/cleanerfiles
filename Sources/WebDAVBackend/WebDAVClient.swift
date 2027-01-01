import Dispatch
import Foundation
import HTTPTransport
import VFS

/// The time limits of protocols.md section 2.4. The fault tests take shorter ones.
struct WebDAVTimeLimits: Sendable {
    /// Of an operation that is quick on every server. The others have their own.
    var reply: Duration = .seconds(30)
    var dataStall: Duration = .seconds(60)
}

/// Sends the requests of protocols.md section 8.3 and reads the documents that answer them.
final class WebDAVClient: Sendable {
    struct Request {
        var method: String
        var path: VFSPath
        /// Known to be a folder, whose address ends in a slash.
        var isFolder = false
        var headers: [String: String] = [:]
        var body: HTTPRequest.Body?
        var isDownload = false
        /// For the operations that a server can take long to finish. Without it `WebDAVTimeLimits.reply` holds.
        var replyTimeout: Duration?
        var followsRedirects = true
    }

    /// Of a document that is no listing.
    static let largestDocument = 1 << 20

    let address: WebDAVAddress
    let answers: PasswordAnswers
    private let transport: HTTPTransport
    private let limits: WebDAVTimeLimits

    init(
        _ configuration: WebDAVConfiguration, limits: WebDAVTimeLimits = WebDAVTimeLimits(),
        checkServer: HTTPTransport.ServerTrustHook? = nil,
        ask: @escaping PasswordAnswers.Ask
    ) throws {
        address = try WebDAVAddress(configuration.url)
        let answers = PasswordAnswers(
            user: configuration.user, authentication: configuration.authentication, ask: ask)
        self.answers = answers
        self.limits = limits
        transport = HTTPTransport(
            answerChallenge: { try await answers.answer($0) }, checkServer: checkServer)
    }

    private init(_ other: WebDAVClient, at address: WebDAVAddress) {
        self.address = address
        answers = other.answers
        transport = other.transport
        limits = other.limits
    }

    /// For another folder of the same server, with the same connections and password. `folder` is its whole path.
    func at(_ folder: VFSPath) -> WebDAVClient { WebDAVClient(self, at: address.moved(to: folder)) }

    func invalidate() {
        transport.invalidate()
        answers.drop()
    }

    /// Returns the response if it is a success, else throws `WebDAVRefusal` or `VFSError`.
    func send(_ request: Request) async throws -> HTTPResponse {
        // Without a second encoding, or a name would be another one.
        let text = address.text(request.path, isFolder: request.isFolder)
        guard let url = URL(string: text, encodingInvalidCharacters: false) else {
            throw VFSError.unsupported(operation: "this WebDAV address")
        }
        var message = HTTPRequest(request.method, url, headers: request.headers, body: request.body)
        // `URLSession` would hand out what a server compresses without a sign of it (protocols.md section 8.6).
        message.headers["Accept-Encoding"] = "identity"
        message.isDownload = request.isDownload
        message.replyTimeout = request.replyTimeout ?? limits.reply
        message.dataStall = limits.dataStall
        message.followsRedirects = request.followsRedirects
        let response = try await transport.send(message)
        guard isSuccess(response.status) else {
            // To its end if it is short, so that the connection can be used again.
            _ = try? await contents(of: response, upTo: 64 << 10)
            throw WebDAVRefusal(status: response.status, retryAfter: response.retryAfter)
        }
        return response
    }

    /// Sends the request, for an answer that has nothing to read. A `207` is a success only if all in it is.
    @discardableResult
    func perform(_ request: Request) async throws -> HTTPResponse {
        let response = try await send(request)
        let document = try await contents(of: response, upTo: Self.largestDocument)
        if response.status == 207, let status = try firstFailure(in: document) { throw WebDAVRefusal(status: status) }
        return response
    }

    func contents(of response: HTTPResponse, upTo limit: Int) async throws -> Data {
        var data = Data()
        while let part = try await response.body.read(upTo: 64 << 10) {
            data += part
            guard data.count <= limit else {
                await response.body.close()
                throw VFSError.protocolViolation(detail: "an answer that is too long")
            }
        }
        return data
    }

    // MARK: - PROPFIND

    static let listed = ["resourcetype", "getcontentlength", "getlastmodified", "creationdate", "getetag"]
    static let quota = ["quota-available-bytes"]

    /// `Depth: 1` if there is an `onMembers`, which gets what is in the folder from another thread.
    func properties(
        _ names: [String], of path: VFSPath, isFolder: Bool = false, replyTimeout: Duration? = nil,
        onMembers: (@Sendable ([Entry]) -> Void)? = nil
    ) async throws -> MultistatusParser.Result {
        try await answer(names, of: path, isFolder: isFolder, replyTimeout: replyTimeout, onMembers: onMembers)
            .properties
    }

    /// With the headers of the server.
    func answer(
        _ names: [String], of path: VFSPath, isFolder: Bool, replyTimeout: Duration? = nil,
        onMembers: (@Sendable ([Entry]) -> Void)? = nil
    ) async throws -> (response: HTTPResponse, properties: MultistatusParser.Result) {
        let body =
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<propfind xmlns=\"DAV:\"><prop>"
            + names.map { "<\($0)/>" }.joined() + "</prop></propfind>"
        var request = Request(method: "PROPFIND", path: path, isFolder: isFolder, replyTimeout: replyTimeout)
        request.headers = ["Depth": onMembers == nil ? "0" : "1", "Content-Type": "application/xml; charset=utf-8"]
        request.body = .data(Data(body.utf8))
        // Linux would leave out the slash that this one is about.
        request.followsRedirects = isFolder
        let response: HTTPResponse
        do {
            response = try await send(request)
        } catch let refusal as WebDAVRefusal where (300..<400).contains(refusal.status) && !isFolder {
            // Apache wants the slash after a folder.
            request.isFolder = true
            request.followsRedirects = true
            response = try await send(request)
        }
        guard response.status == 207 else {
            await response.body.close()
            // `x/net/webdav` leaves out what it may not read, also if nothing else was asked for. The root is what `connect`
            // asks for, and any web server may answer that with `200`.
            if response.status == 200, response["Content-Length"] == "0", path != .root {
                throw WebDAVRefusal(status: 403)
            }
            throw VFSError.unsupported(operation: "PROPFIND")
        }
        let parser = MultistatusParser(
            path: try address.full(path), host: address.host,
            endsInSlash: response.url.absoluteString.hasSuffix("/"))
        return (response, try await read(response.body, with: parser, onMembers ?? { _ in }))
    }

    /// `XMLParser` blocks its thread until the next bytes are there, so it gets one outside of Swift's own.
    private func read(
        _ body: any ByteSource, with parser: MultistatusParser, _ onMembers: @escaping @Sendable ([Entry]) -> Void
    ) async throws -> MultistatusParser.Result {
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    done.resume(
                        returning: Result { try parser.parse({ try Self.nextChunk(body) }, onBatch: onMembers) })
                }
            }
        } onCancel: {
            Task { await body.close() }
        }
        await body.close()
        if Task.isCancelled { throw VFSError.cancelled }
        return try result.get()
    }

    private static func nextChunk(_ body: any ByteSource) throws -> Data? {
        let answer = Answer()
        Task {
            do { answer.value = .success(try await body.read(upTo: 64 << 10)) } catch { answer.value = .failure(error) }
            answer.isThere.signal()
        }
        answer.isThere.wait()
        return try answer.value.get()
    }

    /// The semaphore keeps the two threads apart.
    private final class Answer: @unchecked Sendable {
        let isThere = DispatchSemaphore(value: 0)
        var value: Result<Data?, any Error> = .success(nil)
    }
}
