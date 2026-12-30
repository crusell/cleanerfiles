# Fixtures

Read through `Fixtures`. The subdirectories of `docs/testing.md` section 4.5 are created by the task that adds their first file:

- `listings/` (FTP)
- `transcripts/`: scripted sessions (`testing.md` section 4.3). A transcript that follows a real server names its source and licence at the top.
- `sftp/` (packet captures)
- `sigv4/`: the test vectors of AWS for Signature Version 4, unmodified, with their licence (Apache-2.0); see its README.
- `s3/<server>-<version>/` (S3): XML documents of real servers; see below.
- `webdav/<server>-<version>/`: replies of real WebDAV servers; see below.
- `askpass/`
- `archives/`: all made for this project.
  - `seed.*`: `SeedTree` in each format, with the time 2017-07-14 02:40:01 UTC, modes 644, 755 and 777, and the owner `owner` (501) and group `group` (20) where the format has them. The zip, tar.gz and tar.bz2 are compressed once more with xz, because they are large; the tar is inside `seed.tar.xz`. `seed.7z` is written by our own libarchive: the `bsdtar` of macOS changes accented names.
  - `encrypted-links.zip`: `file` and the link `link`, encrypted with ZipCrypto and the password `password`.
  - `unreadable-link.zip`: `before`, `link` and `after`, encrypted with AES and the same password. `link` was turned into a link afterwards, so libarchive fails for it.
  - `text-1MiB.zst`: 1 MiB of made-up words, for the benchmark.
- `shell-ls/` (legacy SCP): `ls` output of five userlands; see below.
- `scp/` (legacy SCP): the scp protocol on the wire; see below.

## `askpass/`

`prompts.tsv`: one prompt of `ssh` per row, with a tab between the columns. `observed` is `no` for a text that is taken from the `ssh` program and was not seen: no hardware key was tested, and nothing was found that makes `ssh` say that it knows a key of another type. `hint` is `SSH_ASKPASS_PROMPT`; `(unset)` means none. `account` is the user and host that the connection expects. `class` is what the first prompt of an attempt with password authentication counts as. `<SPIKE>` in a prompt stands for a folder that the test fills in.

## `listings/`

Each file starts with lines `# Source:`, `# Licence:`, `# Taken:` and `# Command:` (`LIST` or `MLSD`). After that comes each line of the listing, as raw bytes without its CR (the test appends CR LF), and below it what `Unit_FTP_ListParser` expects. Other lines that start with `# ` are comments, but `# Command: MLSD` switches the parser for the lines after it, so `LIST` comes first where a file has both.

`<server>-<version>.txt` (`vsftpd`, `sftpgo`, `proftpd`) are the replies of the test servers, written by `scripts/test-servers record` (`proftpd` only with the nightly profile). Do not edit them. They have the `SYST` and `FEAT` replies as `# SYST:` and `# FEAT:` lines, then the listings of `seed` and of `seed/names` under `# Command: LIST`, and the same under `# Command: MLSD` where the server offers it. The expectations come from the seed tree and the documented rules, not from the parser. A server can leave seed entries out, such as hidden files.

The expectations:

- `=> kind`, size, time, link target and name, with a tab between them and `-` for a value that is unknown. The time shows its precision: `2016-01-12` (day), `2016-01-12 14:30` (minute), or `2016-01-12 14:30:00Z` (second, zone known). For dates without a year, now is 2017-03-10 23:00 UTC.
- `=> dropped`: part of the listing but no entry (`total`, `.`, `..`).
- `=> skipped`: the line does not parse.
- `=> unsafe`: dropped because of its name.

The licence texts of the sources are in `listings-licences/`, unchanged.

## `s3/`

Response bodies of SeaweedFS, Garage, Amazon S3 and Backblaze B2, one file for each operation or error provoked: `<Operation or Error-Code>-<status>.xml`. There are no added header lines, because a comment would change the document.

`scripts/test-servers record` writes 14 documents for each server that runs (Garage needs the nightly profile): `ListBuckets`, `GetBucketLocation`, `ListObjectsV2-page` (with a continuation token), `-delimiter` and `-empty` (`encoding-type=url`; keys with a space, `+` and a non-ASCII letter), `CreateMultipartUpload`, `ListParts` (first page of two small parts), `CompleteMultipartUpload`, `CopyObject`, `DeleteObjects` and the errors `NoSuchKey`, `NoSuchBucket`, `NoSuchUpload` and `WrongSecret`. It replaces these files one by one, and never removes or changes a file in these directories that it did not write.

- Source: the test servers of `Tests/Servers`, asked with requests signed by `curl`. Recorded on 2026-12-29.
- Versions: SeaweedFS 4.59 (Apache-2.0) and Garage 2.6.0 (AGPL-3.0, used as a test server only). The documents are the answers to our own requests.
- The other documents in these directories were captured by spike S10 on 2026-12-28 and are not made anew: `ListObjectsV2-names` (names that are hard to carry), `ListObjectsV2-marker`, `ListParts-aborted`, `UploadPartCopy` and the other errors. `Error-BadDigest-200` and `Error-EntityTooSmall-200` are Garage accepting what SeaweedFS and AWS refuse. They are unmodified; the access key ids in them were made for that run and no longer exist.
- `aws-2026-12-30/` and `b2-2026-12-30/` are the answers of the providers to our own requests, recorded by `scripts/test-cloud`, which writes them to `.build/cloud/`. The bucket is `examplebucket`, the host `s3.example`, and account, request and host ids, upload ids, tokens and signatures are `REDACTED`. Nothing here comes from R2.
- Redacted in the recorded 14: the access key id is `REDACTED` wherever it appears, host and port are `s3.example`, and `SignatureProvided`, `StringToSign`, `StringToSignBytes`, `CanonicalRequest` and `CanonicalRequestBytes` are `REDACTED`. The secret key appears nowhere.

## `webdav/`

`<request>.headers` has the line `METHOD /path -> HTTP <status>`, with the path of the request, and then the headers as sent. `<request>.xml` is a 207 document, `<request>.body` any other body. `depth0` and `depth1` are of one folder with 18 entries, the same on every server; `depth1-odd` has names that some servers change or leave out.

- `httpd`, `nginx`, `hacdias`, `sftpgo` and `nextcloud` (nightly profile) are written by `scripts/test-servers record`, which replaces a directory as a whole. It makes the two folders as `recording/seed` and `recording/seed-odd` with `Tests/Servers/seed/recording.sh`, which is not the seed tree of the other tests, and removes them afterwards. Recorded on 2026-12-29 from Apache httpd 2.4.72 (Apache-2.0), nginx 1.31.11 with dav-ext (BSD-2-Clause), hacdias/webdav 6.0.2 (MIT), SFTPGo 2.8.0 (AGPL-3.0) and Nextcloud 35.0.4 (AGPL-3.0); the servers under AGPL are test servers only.
- `owncloud`, `rclone` and `sabredav` were captured by spike S11 (December 2026); their paths are `/seed/`.
- Redacted: host and port are `dav.example`; cookies, content security policies, nonces, opaque values, request ids, the Nextcloud instance id and the password are replaced.

## `shell-ls/`

Captured by spike S12 on 28 December 2026 and made for this project. Each `.txt` file is the exact output of the listing command between the two marker lines, byte for byte: some hold invalid UTF-8, ESC, CR and DEL, so do not open and save one in an editor.

A file is `<userland>/<listing>.<variant>.txt`. The listing is the seeded folder that was listed (`names`, `dates` or `large`); `names-C`, `names-en_US` and `names-sv_SE` are `names` listed in that locale (UTF-8 for the last two). The variant is what parses the file.

| Userland | System | How it was run |
|---|---|---|
| `gnu` | Debian 13, GNU coreutils 9.7, OpenSSH 10.0p1 | over SSH |
| `dropbear` | Alpine 3.23, BusyBox 1.37.0, Dropbear 2025.88 | over SSH |
| `openwrt` | OpenWrt 24.10.4, BusyBox 1.36.1, Dropbear 2024.86 | over SSH |
| `chimera` | Chimera Linux, FreeBSD `ls` and `sh` ported to Linux, OpenSSH 10.6p2 | over SSH |
| `macos` | macOS 27.2.1 | local `/bin/sh -c`, not over SSH |

| Variant | Command (`protocols.md` section 5.5) |
|---|---|
| `gnu` | `ls -lan --time-style=+%s --quoting-style=c -- <dir>/` |
| `bsd` | `ls -lan -B -D %s -- <dir>/` |
| `busybox` | `ls -lan --full-time -- <dir>/` |
| `plain` | `ls -lan -- <dir>/` |
| `recover` | the BusyBox recovery pass: for each link and each name with a `?` or a byte outside printable ASCII, the raw name, a `/`, one `ls -land --full-time` line and, for a link, its target |

The `gnu`, `bsd`, `busybox` and `recover` files were taken with `LC_ALL=C` and `TZ=UTC0`, and the `plain` files with `LC_ALL=C` and no `TZ` (the systems run in UTC). The `names-<locale>` files were taken with `LC_ALL` set to that locale and no `TZ`.

`expected.json` holds the seeded entries of the folders `names` and `dates`, under those keys: `name` and `target` (links only) in hexadecimal; `type` as in the mode string; `mode` as a decimal number; `size` (files and links only); `dev` as major and minor (devices only); `mtime` in seconds since 1970. `names` includes names with a newline, which the `plain` variant cannot list. It does not cover the `large` files: `s2g` is 2147483647 bytes, `s4g1` is 4294967297 and `s1t` is 1099511627776. `meta.json` holds `captured_at`, which is "now" for dates without a year, and `uid`, the owner of the seeded entries.

Left in `spikes/S12-scp-listing/fixtures/`:

- `locale.C.new` and `locale.en_US.UTF-8.new` of `gnu`: the same bytes as `gnu/names.gnu.txt` and `gnu/names-sv_SE.gnu.txt`.
- `locale.*.long-iso`: no variant uses that date format.
- `names.doc` of `dropbear` and `openwrt`: BusyBox prints `?` for bytes of the names, and `names.doc-utf8` was taken with `LC_ALL=C.UTF-8`, which the backend does not use.
- the other `*.doc` files of `gnu` and `macos`: plain `ls` on userlands that are listed with their own variant.
- `errors.txt`, `probe.txt` and `r-without-x.txt`: error texts, probe replies and an unreadable folder, not listings for the parser.

## `scp/`

`transcript.txt`: six exchanges with `scp -t` and `scp -f`, captured by spike S12 on 28 December 2026 and made for this project. The files from the five userlands of `shell-ls/` were byte-identical, so there is one. `# ` starts an exchange and names it, `> ` is what the client sent and `< ` what the server sent, written as Python writes bytes. The start marker is left out. File content of 1,024 bytes is shortened to its first 32 bytes and `...<1024 bytes>`; an empty `< b''` is the content of an empty file.
