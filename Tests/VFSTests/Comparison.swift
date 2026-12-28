import VFS

// The types under test have no Equatable conformance, or one that ignores FileName.display, so these
// compare field by field.

func same(_ a: FileName, _ b: FileName) -> Bool {
    a.raw == b.raw && a.display == b.display
}

func same(_ a: VFSPath, _ b: VFSPath) -> Bool {
    a.components.count == b.components.count && zip(a.components, b.components).allSatisfy { same($0, $1) }
}

func same(_ a: Entry, _ b: Entry) -> Bool {
    same(a.name, b.name) && a.kind == b.kind && a.size == b.size && a.modified == b.modified
        && a.created == b.created && a.permissions == b.permissions && a.symlinkTarget == b.symlinkTarget
        && a.isHidden == b.isHidden && a.backendSpecific == b.backendSpecific
}

func same(_ a: Capabilities, _ b: Capabilities) -> Bool {
    a.caseSensitive == b.caseSensitive && a.resumeRead == b.resumeRead && a.resumeWrite == b.resumeWrite
        && a.atomicRename == b.atomicRename && a.sinkPublishesAtomically == b.sinkPublishesAtomically
        && a.bulkRemove == b.bulkRemove && a.copyWithinFileSystem == b.copyWithinFileSystem
        && a.checksums == b.checksums && a.setModifiedOnWrite == b.setModifiedOnWrite
        && a.setModified == b.setModified && a.posixPermissions == b.posixPermissions && a.symlinks == b.symlinks
        && a.trash == b.trash && a.freeSpace == b.freeSpace
        && a.maxConcurrentOperations == b.maxConcurrentOperations && a.readOnly == b.readOnly
        && a.limited == b.limited
}

func same(_ a: WriteOptions.Mode, _ b: WriteOptions.Mode) -> Bool {
    switch a {
    case .create:
        if case .create = b { true } else { false }
    case .truncate:
        if case .truncate = b { true } else { false }
    case .resume(let offset):
        if case .resume(at: offset) = b { true } else { false }
    }
}

func same(_ a: WriteOptions, _ b: WriteOptions) -> Bool {
    same(a.mode, b.mode) && a.expectedSize == b.expectedSize && a.modified == b.modified
        && a.permissions == b.permissions
}

func same(_ a: AttributeChanges, _ b: AttributeChanges) -> Bool {
    a.modified == b.modified && a.created == b.created && a.permissions == b.permissions && a.owner == b.owner
        && a.group == b.group && a.locked == b.locked && a.tags == b.tags
}

func same(_ a: VFSError, _ b: VFSError) -> Bool {
    switch a {
    case .notFound(let x):
        if case .notFound(let y) = b { same(x, y) } else { false }
    case .alreadyExists(let x):
        if case .alreadyExists(let y) = b { same(x, y) } else { false }
    case .permissionDenied(let x):
        if case .permissionDenied(let y) = b { same(x, y) } else { false }
    case .notADirectory(let x):
        if case .notADirectory(let y) = b { same(x, y) } else { false }
    case .isADirectory(let x):
        if case .isADirectory(let y) = b { same(x, y) } else { false }
    case .directoryNotEmpty(let x):
        if case .directoryNotEmpty(let y) = b { same(x, y) } else { false }
    case .insufficientSpace:
        if case .insufficientSpace = b { true } else { false }
    case .quotaExceeded:
        if case .quotaExceeded = b { true } else { false }
    case .nameInvalid(let x):
        if case .nameInvalid(x) = b { true } else { false }
    case .readOnly:
        if case .readOnly = b { true } else { false }
    case .unsupported(let x):
        if case .unsupported(operation: x) = b { true } else { false }
    case .authenticationFailed(let x):
        if case .authenticationFailed(reason: x) = b { true } else { false }
    case .hostKeyRejected:
        if case .hostKeyRejected = b { true } else { false }
    case .certificateRejected(let x):
        if case .certificateRejected(reason: x) = b { true } else { false }
    case .connectionLost:
        if case .connectionLost = b { true } else { false }
    case .timedOut:
        if case .timedOut = b { true } else { false }
    case .serverBusy:
        if case .serverBusy = b { true } else { false }
    case .hostNotFound(let x):
        if case .hostNotFound(x) = b { true } else { false }
    case .connectionRefused:
        if case .connectionRefused = b { true } else { false }
    case .cancelled:
        if case .cancelled = b { true } else { false }
    case .protocolViolation(let x):
        if case .protocolViolation(detail: x) = b { true } else { false }
    case .other(let domain, let code, let message):
        if case .other(domain, code, message) = b { true } else { false }
    }
}
