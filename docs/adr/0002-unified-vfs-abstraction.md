# 0002: One `FileSystem` abstraction for every backend

## Status

Accepted, 2026-12-28.

## Context

The app shows and manipulates files on local volumes, SFTP, legacy SCP, FTP/FTPS, S3, WebDAV and inside archives. Panes, the transfer queue, folder sync, batch rename, Quick Look and remote editing all need the same small set of operations. If each feature knew about each backend, every new backend would touch every feature.

The backends differ in real ways:

- Names: local and S3 names are Unicode strings; SFTP and FTP names are bytes in an encoding the server chooses.
- Structure: S3 has buckets and key prefixes, not directories. Archives are read-only and some formats can only be listed by decompressing the whole stream.
- Abilities: resume, atomic rename, server-side copy, checksums, permissions, symlinks and timestamps with full precision exist on some backends and not others.
- Cost: every remote operation is a network round trip; local listing must feel instant.
- Process: remote backends live in the engine process, while panes live in the app ([ADR 0001](0001-process-model-xpc-engine.md)).

## Decision

1. A single protocol, `FileSystem`, in the dependency-free `VFS` module, is implemented by every backend and by the app-side XPC proxy (`RemoteFileSystem`). Its exact shape is in [../architecture.md](../architecture.md) section 4.
2. The protocol is deliberately small: list, stat, open for read, open for write, create directory, remove one entry, rename, set attributes, make a name from user text (`makeName`) and report capabilities for a path (`capabilities(at:)`), plus optional operations that are gated by capabilities: create a symbolic link, remove many entries in one call (`removeMany`), report the resumable offset of an interrupted write (`resumableWriteOffset`), copy within the file system, checksum, free space and trash. The authoritative list is architecture.md section 4.3.
3. Differences are expressed as data, in `Capabilities`, not as subtypes or downcasts. UI and engines branch on capabilities only. Code outside a backend module must never test which backend it has.
4. Recursive work (copy or delete a tree, compare two trees) is done by `TransferEngine` and `SyncEngine` on top of the primitive operations, so progress, cancellation, conflict handling and retries are implemented once.
5. Names are `FileName` values carrying both the raw bytes and a display string. Paths are absolute component arrays. Each backend maps to and from its native form.
6. Timestamps carry their precision and whether the time zone is known.
7. Listings are asynchronous streams of batches.
8. Byte transfer uses pull (`ByteSource`) and push (`ByteSink`) streams with back-pressure, not whole-file calls.
9. All failures are mapped to `VFSError`. Retry decisions use `VFSError.isRetryable`.
10. A shared conformance test suite in `TestSupport` runs against every backend and the in-memory fake; a backend is not done until it passes ([../testing.md](../testing.md)).

## Alternatives rejected

- **Use `URL` and `FileManager`-style APIs everywhere, with custom URL schemes for remotes.** `URL` cannot carry non-UTF-8 names losslessly, has no notion of capabilities, and invites accidental use of local-only Foundation APIs on remote URLs.
- **A rich protocol with recursive copy, move and delete per backend.** Lets a backend optimise, but duplicates progress, conflict and retry logic seven times and makes behaviour differ between backends. Fast paths that matter (clone, S3 CopyObject, batch delete) are exposed as optional capability-gated operations instead.
- **Protocol hierarchy (`ReadableFileSystem`, `WritableFileSystem`, `ResumableFileSystem`, ...).** Capabilities can vary at run time per server (an FTP server with or without `REST`), which static conformances cannot express.
- **Mount remotes into the local file system (FSKit, FUSE, File Provider) and treat everything as local.** FSKit is reported not ready for network file systems, FUSE needs a third-party kernel or system extension, and local-style APIs hide exactly the latency, resume and error detail a transfer client needs ([ADR 0015](0015-finder-mounting-deferred-extensions-scope.md)).
- **Different abstractions for browsing and for transfer.** Simpler individually, but sync and remote editing need both, and two models drift apart.

## Consequences

Good:

- Adding a backend means implementing one protocol, passing the conformance suite and adding a connection editor form.
- Panes, queue and sync are tested against the in-memory `FileSystem` without any network.
- The same protocol crosses XPC and can later back a Finder extension.

Bad:

- The lowest common denominator must be chosen carefully; backend-specific features (S3 storage class, ACLs, presigned URLs, FTP raw commands) only surface as display-only `backendSpecific` metadata in v1.
- Some backends must emulate primitives (S3 "directories", rename as copy plus delete), and the emulation's cost and non-atomicity must be visible through capabilities and documented in [../protocols.md](../protocols.md).
- `FileName` with raw bytes makes every UI string operation (sort, search, rename) explicit about encoding.

## Spikes

None. The conformance suite is the ongoing check.

## Sources

Design decision; no external API facts beyond those cited in [../architecture.md](../architecture.md) and the backend ADRs (0005 to 0010).
