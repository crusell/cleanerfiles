import Foundation
import VFS

/// What a kind of server does in its own way (protocols.md section 8.5).
enum WebDAVProfile: Sendable, CaseIterable {
    case generic, apache, nginx, nextcloud, ownCloud, sabreDAV

    /// `header` reads the answer to somebody who is logged in.
    init(of client: WebDAVClient, header: (String) -> String?) async throws {
        try await self.init(path: client.address.full(.root), header: header) { folder in
            do {
                let response = try await client.at(folder).send(
                    .init(method: "GET", path: VFSPath.root.appending("status.php")))
                return try await client.contents(of: response, upTo: WebDAVClient.largestDocument)
            } catch {
                // The files can be reached all the same.
                if Task.isCancelled { throw error }
                return Data()
            }
        }
    }

    /// `path` is the whole path of the address. `status` gets the `status.php` of a folder.
    init(path: VFSPath, header: (String) -> String?, status: (VFSPath) async throws -> Data) async throws {
        if let paths = try CloudPaths(path) {
            self.init(status: try await status(paths.installation))
        } else {
            self.init(header)
        }
    }

    /// Of SFTPGo, by its `Server` header. No profile, because one that the user chooses would turn the protection off.
    static func takesBackslashForSlash(_ server: String?) -> Bool {
        server?.lowercased().hasPrefix("sftpgo") == true
    }

    /// Of a server that is no Nextcloud and no ownCloud, from its answer to somebody who is logged in.
    private init(_ header: (String) -> String?) {
        let server = header("Server")?.lowercased() ?? ""
        // SabreDAV runs inside another server, which names itself.
        if header("X-Sabre-Version") != nil {
            self = .sabreDAV
        } else if server.hasPrefix("apache") {
            self = .apache
        } else if server.hasPrefix("nginx") {
            self = .nginx
        } else {
            self = .generic
        }
    }

    /// Of a server with the paths of Nextcloud, from its `status.php`. What is not known to be Nextcloud counts as
    /// ownCloud, which asks for less.
    init(status: Data) {
        let status = (try? JSONSerialization.jsonObject(with: status)) as? [String: Any]
        // A server can have a product name of its own. Only Nextcloud says the other thing.
        let isNextcloud = status?["productname"] as? String == "Nextcloud" || status?["extendedSupport"] != nil
        self = isNextcloud ? .nextcloud : .ownCloud
    }

    /// Takes the modification date in `X-OC-Mtime`, and answers `507` when the quota of the user is used up.
    var isCloud: Bool { self == .nextcloud || self == .ownCloud }
}

/// The addresses that Nextcloud and ownCloud have beside the files.
struct CloudPaths {
    /// The folder of `status.php`.
    let installation: VFSPath
    /// Where the parts of an upload go. nil for a path that is not below `remote.php/dav/files/<user>`: the older
    /// `remote.php/webdav` has no such folder.
    let uploads: VFSPath?

    /// `path` is the whole path of the address. nil if it is of another server.
    init?(_ path: VFSPath) throws {
        let names = path.components
        func isName(_ index: Int, _ allowed: String...) -> Bool {
            names.indices.contains(index) && allowed.contains(names[index].display)
        }
        guard let script = names.indices.first(where: { isName($0, "remote.php") && isName($0 + 1, "dav", "webdav") })
        else { return nil }
        installation = try VFSPath(components: Array(names[..<script]))
        guard isName(script + 1, "dav"), isName(script + 2, "files"), names.count > script + 3 else {
            uploads = nil
            return
        }
        uploads = try VFSPath(components: Array(names[...(script + 1)]))
            .appending("uploads").appending(names[script + 3])
    }
}
