# 0010: Bundled libarchive for archive browsing

## Status

Accepted, 2026-12-28, pending spike S9 (libarchive XCFramework build, notarisation and a 10 GB tar.zst index).

## Context

The product opens archives as folders in a pane, read-only, and extracts chosen items as normal transfers ([architecture.md](../architecture.md) section 1).
It also creates zip archives.
The formats wanted are zip, tar, tar.gz, tar.bz2, tar.xz, tar.zst and 7z.

What the system offers does not cover this:

- AppleArchive handles its own container formats, not zip, tar or 7z as a general tool (the negative is from prior knowledge and **unverified**).
- The Compression framework provides raw codecs only. It has no container parsing, no zstd and no bzip2.
- The system has a libarchive dylib (3.7.4), but the SDK ships no `archive.h`, so it is not a public API. The system build is old and lists no zstd.

Archive formats fall into two groups, and the difference shapes the design:

- zip and 7z keep a directory of their contents, so listing is cheap when the file is seekable.
- tar is a stream. Listing a compressed tar means decompressing all of it once, and reaching entry N means decompressing everything before it.

libarchive (3.8.12, BSD 2-clause) reads all the wanted formats and writes zip.
Its README describes it as "heavily stream-oriented", without random access to contents.

## Decision

1. Bundle libarchive 3.8.x as a static XCFramework, built by our own script (`scripts/build-libarchive.sh`) with zlib, bzip2, xz and zstd, and pinned by version.
2. `ArchiveBackend` is a read-only `FileSystem` over it.
3. Formats in v1: zip, tar, tar.gz, tar.bz2, tar.xz, tar.zst and 7z.
4. Zip creation also uses libarchive, so that no second dependency is needed.
5. For streaming formats the backend builds an index of entries on first open and caches it, so that later opens and folder navigation do not decompress again.
6. An encrypted zip prompts for a password through the engine's credential request.
7. Nested archives (opening an archive that is inside an archive as a folder) are not supported in v1.

The behavioural detail is in [protocols.md](../protocols.md) section 9.

## Alternatives rejected

- **The system `/usr/lib/libarchive.2.dylib`**: no public headers, so we would vendor headers and hope the binary interface holds. It is an old version without zstd, and it changes with OS updates.
- **AppleArchive and the Compression framework**: they do not read the required formats.
- **ZIPFoundation (0.9.21, MIT)**: a good pure-Swift zip library with random access, but zip only and without encryption. It would be a second code path beside libarchive, which is needed anyway for tar and 7z.
- **SWCompression (4.9.1, MIT)**: pure Swift and reads the formats, but it works on data held in memory, which is unsuitable for archives of several gigabytes, and it cannot write zip.
- **Third-party prebuilt XCFrameworks** (for example Lakr233/libarchive.xcframework): a binary supply chain we do not control, with an unclear licence field in one case. They remain a reference for the build.
- **Running `/usr/bin/bsdtar` or `unzip` as a subprocess**: parsing text output, no zstd in the system build, and coarse progress and cancellation.

## Consequences

Good:

- One dependency covers every wanted format, reading and zip writing, under a permissive licence.
- A static library needs no separate signing and loads with the engine.
- Archives appear through the same `FileSystem` abstraction as everything else, so copying out, Quick Look and search need no special cases.
- The index cache makes large compressed tar archives browsable after the first open.
- We control which codecs are compiled in and when the library is updated.

Bad:

- This is the project's only C build. The script, the pinned versions of libarchive, xz and zstd, and their security updates are ours to maintain. The size is estimated at 1 to 2 MB and is **not measured**.
- `ArchiveBackend` is macOS-only in the module table, so its tests do not run in the Linux tier.
- The first open of a large tar.zst or tar.xz costs a full decompression pass.
- Extracting one entry from a tar stream, or from a solid 7z block, costs decompressing what precedes it. Extraction is fast only in archive order.
- A remote archive must be downloaded completely before it can be browsed.
- Archives are read-only. Adding to or changing an archive is not possible in v1.
- Encrypted 7z is believed to be unreadable by libarchive (**unverified**); it is reported as unsupported.
- File names in old zip files are in legacy encodings; the automatic choice can be wrong.
- libarchive parses untrusted input in the engine process. A crash takes down running transfers, which the journal then resumes ([architecture.md](../architecture.md) section 2, rule 6).

## Spikes

- **S9**: build the arm64 XCFramework, link it into the engine and notarise the app. Index a 10 GB tar.zst and a 100,000-entry zip, measuring time, memory, index size and single-entry extraction. Run fixtures for legacy name encodings, an AES-encrypted zip, a solid 7z and an encrypted 7z. Pass is a clean notarisation, a tar.zst index in under 60 s with under 500 MB of memory, and a cached reopen in under 1 s. If memory is too high the index moves to SQLite; if AES needs a crypto library, encrypted zip is dropped or the library is added by a new ADR.

Details: [protocols.md](../protocols.md) section 13.

## Sources

All checked 2026-12-27 in [research/ftp-s3-webdav-archives.md](../research/ftp-s3-webdav-archives.md) (section D).

- libarchive 3.8.12 (2026-12-22): https://github.com/libarchive/libarchive/releases
- libarchive licence: https://github.com/libarchive/libarchive/blob/master/COPYING
- libarchive formats and the "stream-oriented" statement: https://github.com/libarchive/libarchive/blob/master/README.md
- zip seeking reader: https://github.com/libarchive/libarchive/blob/master/libarchive/archive_read_support_format_zip.c
- System library: local macOS 27 SDK (`usr/lib/libarchive.2.tbd` present, no `archive.h`); local `bsdtar --version` reporting libarchive 3.7.4 without zstd
- AppleArchive: https://developer.apple.com/documentation/applearchive
- Compression framework algorithms: https://developer.apple.com/documentation/compression/compression_algorithm
- ZIPFoundation 0.9.21 (2026-11-21): https://github.com/weichsel/ZIPFoundation
- SWCompression 4.9.1 (2026-06): https://github.com/tsolomko/SWCompression
- Prebuilt packages: https://github.com/Lakr233/libarchive.xcframework , https://github.com/kmworks/libarchive-swift
- **Unverified**: binary-size estimate; AppleArchive's lack of zip and tar support; libarchive's use of CommonCrypto for AES zip; libarchive's handling of encrypted 7z.
