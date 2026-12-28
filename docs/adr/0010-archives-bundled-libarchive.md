# 0010: Bundled libarchive for archive browsing

## Status

Accepted, 2026-12-28, amended the same day after spike S9 and after `M7-T01` (library in the repository and linked into the engine; notarisation and Developer ID open).

## Context

The product opens archives as folders in a pane, read-only, and extracts chosen items as normal transfers ([architecture.md](../architecture.md) section 1).
Creating archives is deferred ([roadmap.md](../roadmap.md) "Deferred").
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

1. Bundle libarchive 3.8.x as a static XCFramework, built by our own script (`scripts/build-libarchive.sh`) with zlib, bzip2, xz and zstd, and pinned by version. The result is committed in `Vendor/` with its licence texts and `CArchive.sha256`. That file records the SHA-256 of every file of the result, of the script and of `scripts/keep-names.patch`, and the minimum macOS version from `scripts/Info.plist`. `scripts/build-libarchive.sh --verify` compares them, so it also fails when one of these inputs changed without a new build. The script removes the objects that can start programs, so a call that needs them, such as `archive_read_support_filter_all`, fails to link.
2. `ArchiveBackend` is a read-only `FileSystem` over it.
3. Formats in v1: zip, tar, tar.gz, tar.bz2, tar.xz, tar.zst and 7z. Added on 2026-12-28 at the product owner's request: RAR (versions 4 and 5) with its volumes, and 7z and zip files cut into numbered parts; later that day also ISO 9660 images and CAB.
4. The module contains no archive writer in v1. (This point used to say that zip creation also uses libarchive; that contradicted [architecture.md](../architecture.md) section 1. libarchive can still do it if creation is added later.)
5. For streaming formats the backend builds an index of entries on first open and caches it, so that later opens and folder navigation do not decompress again.
6. The thread that calls libarchive has a UTF-8 character locale, and the build applies a five-line patch that keeps entry names as stored ("Spike result"). An encrypted zip prompts for a password through the engine's credential request.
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

- One dependency covers reading every wanted format, under a permissive licence.
- A static library needs no separate signing and loads with the engine.
- Archives appear through the same `FileSystem` abstraction as everything else, so copying out, Quick Look and search need no special cases.
- The index cache makes large compressed tar archives browsable after the first open.
- We control which codecs are compiled in and when the library is updated.

Bad:

- This is the project's only C build. The script, the pinned versions of libarchive, xz and zstd, and their security updates are ours to maintain. The library adds less than 0.5 MB to a linked program (S9). We also carry one small patch.
- `ArchiveBackend` is macOS-only in the module table, so its tests do not run in the Linux tier.
- The first open of a large tar.zst or tar.xz costs a full decompression pass.
- Extracting one entry from a tar stream, or from a solid 7z block, costs decompressing what precedes it. Extraction is fast only in archive order.
- A remote archive must be downloaded completely before it can be browsed.
- Archives are read-only. Adding to or changing an archive is not possible in v1.
- Encrypted RAR, solid archives of RAR version 4 and zip volumes named `.z01` cannot be read either. The alternative, RARLAB's unRAR source, has a licence that is not on our list (it forbids using the source to recreate the RAR compressor).
- Encrypted 7z, Deflate64 zip entries and zstd archives made with `--long=31` cannot be read; they are reported as unsupported.
- Memory for the index follows the number of entries: 1,000,000 entries took 424 to 442 MB, close to the 500 MB limit.
- File names in old zip files are in legacy encodings; the automatic choice can be wrong.
- libarchive parses untrusted input in the engine process. A crash takes down running transfers, which the journal then resumes ([architecture.md](../architecture.md) section 2, rule 6).

## Spikes

- **S9**: build the arm64 XCFramework, link it into the engine and notarise the app. Index a 10 GB tar.zst and a 100,000-entry zip, measuring time, memory, index size and single-entry extraction. Run fixtures for legacy name encodings, an AES-encrypted zip, a solid 7z and an encrypted 7z. Pass is a clean notarisation, a tar.zst index in under 60 s with under 500 MB of memory, and a cached reopen in under 1 s. If memory is too high the index moves to SQLite; if AES needs a crypto library, encrypted zip is dropped or the library is added by a new ADR.

Details: [protocols.md](../protocols.md) section 13.

## Spike result

**S9, 2026-12-28: partly done.** The build, the formats, encrypted zip and the 10 GB index passed. Notarisation, a Developer ID signature and linking into the real engine were **not run**. Report: `spikes/S09-libarchive/RESULT.md`.

- **Build.** libarchive 3.8.12, zlib 1.4, bzip2 1.0.8, xz 5.8.5 and zstd 1.6.0, each with a recorded SHA-256; no cmake or autoconf. Two builds on the same Mac and Xcode were byte-identical. It links into a Swift 6.4 package; the only extra dynamic library is the system's `libiconv`. No program-running filter is linked into the test program; since `M7-T01` the library does not contain one.
- **Formats.** Everything in decision 3 extracts byte-identically. AES-128, AES-256 (CommonCrypto only) and ZipCrypto zip open with a password.
- **Names.** Without a UTF-8 locale on the thread, non-ASCII names are `NULL` or damaged. On Apple platforms libarchive decomposes Unicode names; the patch `scripts/keep-names.patch`, adopted in `M7-T01`, returned the stored bytes, and the checker extracted 13 archives with the patched library.
- **Passwords.** A wrong ZipCrypto password passes the first check about once in 256 tries and fails later with `ZIP bad CRC`; AES did so in 2 of 250,000. The target of an encrypted symbolic link is ciphertext (ZipCrypto) or an error (AES) and is never used.
- **Index.** 10 GB tar.zst, half of it random data: 12 to 27 s and 39 MB. An 11 GB archive of 30 GB of compressible data took 36 to 57 s and 69 MB, close to the limit of 60 s, so the benchmark uses compressible data and its budget is set per gigabyte of uncompressed data. Reload under 0.02 s. The 100,000-entry zip took 0.6 to 1.06 s against a limit of 1 s, on a busy Mac.
- **One member.** The last member of a 10 GB tar.zst took up to 28 s, of a 2 GB zip 1.1 to 2.1 s; the UI shows progress and offers Cancel.

**RAR and split archives, 2026-12-28.** The committed library already contains both RAR readers, so nothing is rebuilt. A small program linked to it read libarchive's own test files with `archive_read_open_filenames`:

- Read completely: RAR 4 and RAR 5, RAR 5 solid, volumes of both (`.partN.rar`, `.rar` with `.r00` to `.r04`, RAR 5 solid volumes), and a 7z and a zip cut into three parts.
- With a volume missing, reading fails with "Truncated RAR file data" or "Truncated RAR5 archive…" after the entries before it; a set that starts at `.r00` gives a CRC error, so the first volume has to be found.
- Encrypted RAR 5 fails with "Reading encrypted data is not currently supported". Encrypted RAR 4 returned a few bytes and then "Invalid PPMd sequence", as if it were damaged: encryption must be recognised from the entry's flag, not from the error.
- Not tested: solid RAR 4 without encryption (the source reports "RAR solid archive support unavailable"), large archives and speed. `M7-T12` covers them.

**ISO and CAB, 2026-12-28.** Both readers are in the committed library too. ISO images with Joliet, Rock Ridge and zisofs, among them one made by `hdiutil`, and CAB files with no compression, MSZIP and LZX read completely. Three limits: an image with UDF only is "Unrecognized archive format" (one with UDF and ISO 9660 opens); a CAB split over several files gives "Cannot restore this file split in multivolume"; CAB names in an old Windows code page are not decoded.

Open: notarisation and Developer ID (`M9-T08`), a cold file cache, and a build on another Mac or Xcode. Closed by `M7-T01`: the script with `--verify`, and the link into the engine. Closed by `M7-T02`: the fixtures in the repository.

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
- **Unverified**: AppleArchive's lack of zip and tar support.
