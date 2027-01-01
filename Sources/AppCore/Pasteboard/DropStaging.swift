import ConnectionStore
import Darwin
import Foundation
import LocalFS
import Synchronization
import VFS

/// The folders into which other apps write the files that they have promised, until one job moves them on (ui.md
/// section 4.3).
///
/// The one exception to rule 2 of architecture.md section 2, that the app never changes the file system: the app itself
/// creates, marks and cleans its own folder `Caches/org.crusell.cleanerfiles/Drops`. Of what is outside it, this only
/// creates the folders that lead there when they are missing. The engine moves the files out.
///
/// A folder whose job the engine may have has a mark beside it, `<UUID>.job`, and is never cleaned at launch. Every
/// doubt keeps a folder. All file access runs off the main actor and off the cooperative pool.
public final class DropStaging: Sendable {
    /// `~/Library/Caches/org.crusell.cleanerfiles/Drops`. Computing it creates nothing.
    public static let system: DropStaging = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        // The folder in Caches has the same name as that in Application Support (architecture.md section 1.1).
        let name = ConnectionLibrary.defaultDirectory.deletingLastPathComponent().lastPathComponent
        return DropStaging(directory: caches.appending(path: name).appending(path: "Drops"))
    }()

    /// `Drops/<UUID>`.
    package struct Folder: Hashable, Sendable {
        package let id: UUID
        package let url: URL
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.drops")
    /// Of the folders that this instance has made, so that they are in use and not abandoned.
    private let made = Mutex<Set<UUID>>([])

    package init(directory: URL) {
        self.directory = directory
    }

    // MARK: - Before the job

    /// Throws when Drops is a link, because nothing may be created elsewhere.
    package func makeFolder() async throws -> Folder {
        try await onQueue {
            let id = UUID()
            let folder = Folder(id: id, url: self.url(of: id))
            let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            do {
                try FileManager.default.createDirectory(
                    at: self.directory, withIntermediateDirectories: true, attributes: attributes)
                guard self.directory.item == .folder else { throw CocoaError(.fileWriteFileExists) }
                // Before the folder exists, so that `removeAbandoned` never finds one that it does not know.
                _ = self.made.withLock { $0.insert(id) }
                try FileManager.default.createDirectory(
                    at: folder.url, withIntermediateDirectories: false, attributes: attributes)
            } catch {
                throw stagingError(error)
            }
            return folder
        }
    }

    /// The items really received: direct children of the folder that exist, each once. Anything else is left out. The
    /// other app says where it has written, which is not to be trusted.
    package func received(_ urls: [URL], in folder: Folder) async -> [VFSPath] {
        await onQueue {
            guard self.isStaged(folder), let identity = folder.url.identity,
                let path = folder.url.pathBytes.flatMap({ try? vfsPath($0) })
            else { return [] }
            var items: [VFSPath] = []
            for url in urls where url.isFileURL {
                guard let bytes = url.pathBytes, bytes.first == UInt8(ascii: "/"), let name = bytes.pathNames.last,
                    !bytes.pathNames.contains(where: { $0.elementsEqual("..".utf8) }),
                    // The item is named by the real folder and the last name, whatever way the URL took to it.
                    let item = try? path.appending(FileName(raw: Data(name))), !items.contains(item),
                    url.deletingLastPathComponent().identity == identity, let place = fileURL(item),
                    [.folder, .other].contains(place.item)
                else { continue }
                items.append(item)
            }
            return items
        }
    }

    /// Writes the mark `Drops/<UUID>.job`, before the engine is asked to take the job.
    package func willSubmit(_ folder: Folder) async throws {
        try await onQueue {
            guard self.isStaged(folder) else { throw stagingError(CocoaError(.fileNoSuchFile)) }
            do {
                // Without overwriting, which also follows no link. A mark that is there already is as good.
                try Data().write(to: self.mark(of: folder.id), options: .withoutOverwriting)
            } catch CocoaError.fileWriteFileExists {
            } catch {
                throw stagingError(error)
            }
        }
    }

    // MARK: - After the job

    /// The engine has taken no job: removes the folder and its mark.
    package func notSubmitted(_ folder: Folder) async {
        await onQueue {
            guard self.isStaged(folder) else { return }
            // The mark first: a folder that is left without one goes at the next launch.
            unlink(self.mark(of: folder.id))
            self.remove(folder.id)
        }
    }

    /// The job has ended: removes the folder if nothing is left in it, and only then the mark. What the job has not moved
    /// is kept, because the user may have it nowhere else.
    package func finished(_ folder: Folder) async {
        await onQueue {
            guard self.isStaged(folder) else { return }
            let isRemoved = self.url(of: folder.id).withUnsafeFileSystemRepresentation { $0.map { rmdir($0) } } == 0
            if isRemoved { unlink(self.mark(of: folder.id)) }
        }
    }

    /// No drop came: removes the folder if this instance has made it and it has no mark.
    package func discard(_ folder: Folder) async {
        await onQueue {
            guard self.made.withLock({ $0.contains(folder.id) }), self.isStaged(folder) else { return }
            self.remove(folder.id)
        }
    }

    /// Once at launch: removes the folders whose job never started. Never creates Drops.
    public func removeAbandoned() async {
        await onQueue {
            guard self.directory.item == .folder,
                let names = try? FileManager.default.contentsOfDirectory(atPath: self.directory.path)
            else { return }
            for name in names {
                // Only a name exactly as `makeFolder` writes it.
                guard let id = UUID(uuidString: name), id.uuidString == name,
                    !self.made.withLock({ $0.contains(id) }), self.url(of: id).item == .folder
                else { continue }
                self.remove(id)
            }
        }
    }

    // MARK: - Files

    private func url(of id: UUID) -> URL { directory.appending(path: id.uuidString, directoryHint: .isDirectory) }

    private func mark(of id: UUID) -> URL { directory.appending(path: id.uuidString + ".job") }

    /// Whether the folder is a real one in a real Drops, and not replaced by a link.
    private func isStaged(_ folder: Folder) -> Bool {
        directory.item == .folder && folder.url == url(of: folder.id) && folder.url.item == .folder
    }

    /// With everything in it, unless it has a mark or that cannot be told. Links in it are removed and not followed.
    private func remove(_ id: UUID) {
        guard mark(of: id).item == .missing else { return }
        // A folder that cannot be removed now is found again at the next launch.
        try? FileManager.default.removeItem(at: url(of: id))
    }

    /// One at a time, so that no folder is looked at while it is made or removed.
    private func onQueue<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: body)) }
        }
    }

    private func onQueue<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }
}

/// Without a path and without the text of the system, which has the path in it.
private func stagingError(_ error: any Error) -> VFSError {
    if (error as? CocoaError)?.code == .fileWriteOutOfSpace { return .insufficientSpace }
    let error = error as NSError
    return .other(domain: error.domain, code: error.code, message: "staging")
}

@discardableResult
private func unlink(_ url: URL) -> Int32? {
    url.withUnsafeFileSystemRepresentation { $0.map { Darwin.unlink($0) } }
}

/// What is at a place itself: a link is no folder, wherever it leads.
private enum StagedItem { case missing, folder, other, unknown }

private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
}

extension URL {
    fileprivate var item: StagedItem {
        var status = stat()
        let code = withUnsafeFileSystemRepresentation { $0.map { lstat($0, &status) == 0 ? 0 : errno } }
        return switch code {
        case 0: status.st_mode & S_IFMT == S_IFDIR ? .folder : .other
        case ENOENT: .missing
        default: .unknown
        }
    }

    /// Of what a link leads to.
    fileprivate var identity: FileIdentity? {
        var status = stat()
        guard withUnsafeFileSystemRepresentation({ $0.map { stat($0, &status) } }) == 0 else { return nil }
        return FileIdentity(device: status.st_dev, inode: status.st_ino)
    }

    /// nil for a path that the file system cannot have.
    fileprivate var pathBytes: Data? {
        withUnsafeFileSystemRepresentation { $0.map { Data(bytes: $0, count: strlen($0)) } }
    }
}

extension Data {
    fileprivate var pathNames: [Data] { split(separator: UInt8(ascii: "/")) }
}
