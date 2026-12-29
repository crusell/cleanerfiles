# 0014: Test infrastructure

## Status

Accepted, 2026-12-28. Spike S8 passed with changes the same day: the Linux tier stays, and some HTTP features are tested on macOS only ("Spike result").

## Context

CleanerFiles talks to SFTP, legacy SCP, FTP, FTPS, S3 and WebDAV servers. Most defects in such clients come from differences between server implementations and from network failures, not from the happy path. The tests therefore need real servers of several implementations and a way to inject faults deterministically.

Terms used below. A **portable module** is a module that architecture.md section 3 marks "portable": it must build and pass tests on Linux arm64. A **test server** is a real server program that tests connect to. **Compose** is the `docker compose` file format and command for describing and starting several containers together. **toxiproxy** is a TCP proxy whose HTTP interface lets a test add faults, called toxics, to a connection.

Constraints found during research ([research/testing.md](../research/testing.md)):

- Hosted GitHub Actions macOS runners on Apple silicon do not support nested virtualisation, so they cannot run containers. The only hosted image with macOS 27 is `xcode-27`; there is no `macos-27` label.
- Apple's `container` tool has no compose support, and containers on its custom networks cannot find each other by bare service name.
- MinIO and LocalStack, the usual S3 test servers, have archived repositories. Several popular server images (`atmoz/sftp`, `fauria/vsftpd`, `stilliard/pure-ftpd`, `bytemark/webdav`) are amd64-only or stale.
- No mature Testcontainers library exists for Swift.
- `swift test --filter tag:` arrives only in Swift 6.5; Xcode 27 ships Swift 6.4.
- When this record was written the product owner had not decided whether a hosted CI service would be set up. On 2026-12-28 the product owner decided for GitHub Actions for tests, starting with `ci.yml`, and for local releases as in the sibling apps: there is no release workflow ([roadmap.md](../roadmap.md) section 6, Q3 and Q9).
- The app has no Xcode project ([ADR 0016](0016-toolchain-and-dependency-policy.md)); `scripts/bundle.sh` assembles it. Tests that need the assembled app therefore cannot be hosted by an Xcode test bundle of the app.

## Decision

1. **Frameworks.** Swift Testing for all unit and integration tests, including the XPC tier: the `XPC_` suites run under `swift test` and drive the bundled engine through the helper executable `EngineProbe` in a debug bundle (testing.md section 12). XCUITest only for a UI smoke tier of at most 10 tests, which exists from roadmap milestone 8, when the extensions' Xcode project appears; until then UI behaviour is checked by `Unit_App_` suites and described manual steps (testing.md section 13).
2. **One compose file.** All test servers are described in `Tests/Servers/compose.yaml` and started by `scripts/test-servers up`, which wraps `docker compose up -d --wait`. The file uses only the common compose subset. Colima is the documented default runtime on developer Macs; Docker Desktop and OrbStack also work. Apple's `container` is not supported for now.
3. **Tests never start servers.** The script writes endpoints to `Tests/Servers/.env.generated`; tests read them and skip with `.enabled(if:)` when a server is absent. The same tests then run unchanged against containers on a Mac and on Linux. The native binaries on macOS differ: the user is the current account, sshd takes keys only, and nothing confines a session to its login directory, so only suites written for that run there (testing.md section 6).
4. **Servers.**
   - Our own Alpine-based Dockerfiles for OpenSSH `sshd`, vsftpd, ProFTPD and Dropbear, one image per program with one configuration file per scenario.
   - SFTPGo 2.8.0 as a second server for SFTP, FTP, FTPS and WebDAV. It is AGPL-3.0 and is used as an unmodified upstream image, as a separate process, for tests only. It is never linked, bundled or shipped.
   - SeaweedFS 4.59 as the primary S3 server and **Garage v2.6.0** as the second S3 implementation in the nightly tier.
   - Apache httpd with `mod_dav`, nginx with its dav modules, `hacdias/webdav` and Nextcloud (nightly) for WebDAV.
   - Upstream images are pinned by tag and digest.
5. **Fault injection.** Every test connection goes through toxiproxy 2.13.0, so the fault tier uses the same endpoints as the integration tier. For FTP, each server has a fixed range of four passive ports, advertises `127.0.0.1`, and has one proxy per passive port with the same port number. Stalls use `docker compose pause`; true half-open connections use `netem` inside the server container, with `iptables` as the fallback.
6. **Tiers and filtering.** Suite names follow `<Tier>_<Area>_<Subject>` so that `swift test --filter` can select a tier and a protocol. Suites also carry tags for the later move to Swift 6.5.
7. **CI shape (GitHub Actions; decided 2026-12-28).** Portable modules are tested on `ubuntu-24.04-arm` against the compose stack. A macOS job on `xcode-27` builds everything and runs unit tests, local file system tests, XPC tests (after `BUNDLE_CONFIG=debug CODESIGN_IDENTITY=- scripts/bundle.sh`) and a smoke tier against native server binaries (SFTPGo, toxiproxy `darwin-arm64`, the system `sshd` where possible). A nightly matrix and a weekly test against real AWS S3 are optional. CI runs tests only: there is no release workflow and no signing key in CI. The first version of `ci.yml` has the shape of the sibling apps' workflow (build, `swift test`, an ad hoc signed bundle). Every tier has a documented local command, so nothing depends on CI existing.
8. **A conformance suite** in `TestSupport` that every `FileSystem` implementation must pass is the main cross-backend guarantee.

The full description is [testing.md](../testing.md).

Choice of the second S3 server. The purpose of a second implementation is to catch code that works only because of SeaweedFS's particular ETag format, error documents or pagination. Garage was chosen over RustFS and Versity S3 Gateway for three reasons. Its documentation states, verified, that path-style addressing, virtual-hosted addressing, presigned URLs and multipart uploads are implemented, which is exactly the set v1 uses. It is a mature, independently written server that self-hosting users of this app actually run, so compatibility with it has product value. Its known gaps (no bucket versioning, no access-control-list endpoints) concern features v1 does not use. Its AGPL-3.0 licence is acceptable on the same terms as SFTPGo's.

## Alternatives rejected

| Alternative | Reason for rejection |
|---|---|
| XCTest for unit and integration tests | Swift Testing has parameterised tests, traits for conditions and scoping, exit tests and attachments, all of which this design uses. XCTest remains only where it is the sole option (XCUITest). |
| Apple `container` as the runtime | No compose, no bare-name service discovery, no Docker API. Revisit when that changes. |
| Docker Desktop or OrbStack as the documented default | Both need a paid licence for some commercial use. Colima is MIT and uses the same `docker` command. They still work for developers who have them. |
| A Testcontainers-style library that starts containers from test code | Nothing mature exists for Swift; it would be a new dependency; and tests that start containers cannot run against native binaries on a macOS runner. |
| Public convenience images for sshd and FTP servers | The well-known ones are amd64-only or stale, and none gives full control over configuration for chroot, missing SFTP subsystem, TLS session reuse or implicit TLS. Own Dockerfiles are about 20 lines each. |
| MinIO or LocalStack for S3 | Both repositories are archived; MinIO no longer publishes images. |
| RustFS as second S3 server | Version 1.1.0 is young; expected behaviour changes would make the nightly tier noisy. |
| Versity S3 Gateway as second S3 server | A sound permissive option, but the research verified less about its S3 coverage than about Garage's, and fewer users of this app run it. It is the replacement if Garage proves unsuitable. |
| Pumba for network faults | It needs the Docker API and Linux primitives and adds a tool; toxiproxy plus `pause` and `netem` cover the catalogue. |
| macOS `pfctl`/`dnctl` or Network Link Conditioner | They need root, are machine-wide and handle loopback poorly. Manual exploration only. |
| Containers on hosted macOS runners | Impossible: no nested virtualisation. |
| A Linux job hosting servers for a macOS job through a tunnel | Separate virtual machines with no shared network; a tunnel makes fault injection non-deterministic and FTP data connections fragile. |
| A self-hosted Mac runner as the baseline | It costs hardware and upkeep that hosted GitHub Actions runners avoid. Spike S8 passed, so this fallback is not needed. |
| Snapshot tests of the UI | New dependency and unstable reference images; see testing.md section 13. |

## Consequences

- Portable modules must really be portable. The package must build on Linux without AppKit, Network.framework, Security or XPC, as architecture.md already requires. This is the largest coupling between architecture and tests.
- vsftpd, ProFTPD and Linux OpenSSH specifics are not tested on macOS in hosted CI; they are tested on Linux and on developer Macs with Colima. macOS-specific code paths meet real servers only through the native smoke tier, which has no S3 server.
- Developers need Colima (or an equivalent) with about 6 GB of memory for the full stack.
- There are about 25 small containers and about 150 published ports. The port plan in testing.md section 6 is the single source and must be kept in step with `compose.yaml` and `toxiproxy.json`.
- Active-mode FTP against a real server is tested on Linux hosts only.
- Two AGPL programs (SFTPGo, Garage) run in tests. Their code must never be copied into the repository and their binaries must never enter the app bundle.
- Image versions drift; a scheduled dependency update (for example Renovate) is needed once the first workflow, `ci.yml`, exists.

## Spikes

- **S8, Linux portability of the portable modules.** Question, method, pass criteria and fallback are in testing.md section 20. Fallback in short: run the compose tiers only on developer Macs and a self-hosted Mac runner.
- **S13, XPCSession.** Decides how the XPC test tier is built; see testing.md section 20.
- **S3, FTPS session reuse.** Was also meant to prove the FTP proxy pattern (passive range, advertised address, same-numbered proxies) on Colima. It ran on 2026-12-28 without toxiproxy and on Docker Desktop, so that part is **untested** and falls to roadmap task `M5-T07`.
- Smaller checks done while building the stack, each with a stated fallback in testing.md: `netem` in the runtime's kernel, the `--no-parallel` flag with Swift Testing, resolution of `*.localhost`, native macOS binaries of SFTPGo, the system `sshd` on a high port. The PAM module for TOTP is checked and works (M3-T01: Alpine packages `openssh-server-pam`, `google-authenticator` and `linux-pam`). Checked with M3-T02: `netem` in the kernel of Docker Desktop, `--no-parallel` with Swift Testing, and the system `sshd` unprivileged on a high port. Still open: `netem` in Colima and OrbStack, and a native macOS binary of SFTPGo.

## Spike result

**S8, 2026-12-28: passed with changes; the Linux tier stays.** Swift 6.4.4 in Ubuntu 24.04 arm64 containers on a Mac, not on a real `ubuntu-24.04-arm` runner. An independent check repeated the main results. Report: `spikes/S08-linux-portability/RESULT.md`; the macOS-only suites are listed in [testing.md](../testing.md) section 20.

- **Modules.** All 14 portable modules and `cfm-askpass` build without warnings and pass their tests. Only `VFS` and `Diagnostics` had real content; the others were placeholders.
- **Uploads** stream on Linux with flat memory and `Content-Length`. The source ran 448 to 768 KiB ahead of a stalled server on the two platforms. `didSendBodyData` lags on both platforms, so it is no measure of progress or read-ahead.
- **Downloads.** `URLSessionTask.suspend()` bounds memory on neither platform and corrupts data on Linux. Blocking the delegate callback works on macOS only; 8 MiB `Range` requests work on both.
- **Cancelling** a fast single `GET` on Linux can be lost entirely: the whole file arrives and the task ends without an error. With ranges it takes 1 to 15 ms.
- **macOS only**: Digest, NTLM, the server-trust hook, back-pressure and cancelling of a single full-speed `GET`, and a relay between two HTTP sessions with a slow source.
- **ssh** must be supervised with `posix_spawn` on Linux, and the ControlMaster no longer uses `-N` ([ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md)).
- **Speed is not established.** The Mac was under heavy load (9 to 53). The first run met 50 MiB/s everywhere; the check missed it several times on macOS and once on Linux. Memory stayed within 64 MiB in every round in which the reader kept up.

Open: a real runner, load below 6, NTLM against a real server, HTTP/2, proxies, S3, and the modules that are still placeholders.

## Sources

All checked 2026-12-27 unless marked.

- Apple `container` 1.8.0 (2026-12-15), networking and compose status: https://github.com/apple/container/releases , https://github.com/apple/container/blob/main/docs/networking.md , https://github.com/apple/container/issues/1809 , https://github.com/apple/container/issues/2217
- Colima v0.10.3 (2026-06-04), MIT: https://github.com/abiosoft/colima
- Docker Desktop licence: https://docs.docker.com/subscription/desktop-license/ ; OrbStack licence: https://docs.orbstack.dev/licensing
- GitHub runner images, `xcode-27` (macOS 27.0.1): https://github.com/actions/runner-images#available-images , https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md , deployment-target issue https://github.com/actions/runner-images/issues/15597
- No nested virtualisation on arm64 macOS runners: https://github.com/github/docs/blob/main/data/reusables/actions/macos-runner-limitations.md , https://github.com/actions/runner-images/issues/13505
- toxiproxy v2.13.0 (2026-10-14), MIT, `darwin-arm64` binary: https://github.com/Shopify/toxiproxy , https://github.com/Shopify/toxiproxy/releases/tag/v2.13.0
- SFTPGo v2.8.0 (2026-12-08), AGPL-3.0: https://github.com/drakkan/sftpgo , https://docs.sftpgo.com/latest/
- SeaweedFS 4.59 (2026-12-21), Apache-2.0: https://github.com/seaweedfs/seaweedfs
- Garage v2.6.0 (2026-11-24), AGPL-3.0, S3 compatibility: https://garagehq.deuxfleurs.fr/documentation/reference-manual/s3-compatibility/
- RustFS 1.1.0 (2026-12-18): https://github.com/rustfs/rustfs ; Versity S3 Gateway v1.12.0 (2026-12-07): https://github.com/versity/versitygw
- MinIO archived: https://github.com/minio/minio ; LocalStack archived: https://github.com/localstack/localstack
- vsftpd options: https://security.appspot.com/vsftpd/vsftpd_conf.html ; ProFTPD `mod_tls` and `mod_sftp`: http://www.proftpd.org/docs/contrib/mod_tls.html , http://www.proftpd.org/docs/contrib/mod_sftp.html
- Apache `mod_dav` (httpd 2.4.72): https://httpd.apache.org/docs/2.4/mod/mod_dav.html ; nginx dav module: https://nginx.org/en/docs/http/ngx_http_dav_module.html ; `hacdias/webdav` v6.0.2: https://github.com/hacdias/webdav
- Swift Testing proposals (filter by tag ST-0025 in Swift 6.5, repetition ST-0024 in 6.4, exit tests ST-0008 in 6.2, scoping traits ST-0007 in 6.1): https://github.com/swiftlang/swift-evolution/tree/main/proposals/testing
- Testcontainers status: https://github.com/testcontainers/testcontainers-native
- Unverified: `sch_netem` in the Colima and OrbStack kernels; a macOS arm64 release binary of SFTPGo; the Alpine package for `pam_google_authenticator`; `*.localhost` resolution on macOS 27 and Ubuntu 24.04; the Garage image name and its virtual-hosted configuration option; whether the `xcode-27` image differs from other macOS images in nested virtualisation (assumed not).
