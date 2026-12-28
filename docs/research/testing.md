# Test strategy research: protocol engine (SFTP/SCP/FTP/FTPS/S3/WebDAV)

Researched 2026-12-27. Target: macOS 27+, arm64, Swift 6 (Xcode 27 = Swift 6.4), Swift Testing.
Legend: **[V]** verified this session against the linked source; **[U]** not verified this session (from prior knowledge or secondary source) - re-check before relying on it.
Method: GitHub REST API (repo metadata, READMEs, release lists), Docker Hub tag API (architectures), project doc pages.

---

## 1. Container runtime on macOS (local dev + CI)

### 1.1 Apple `container` / Containerization
- **[V]** `apple/container` latest release **1.8.0 (2026-12-15)**; 1.0.0 shipped 2026-06-09; Apache-2.0; very active. https://github.com/apple/container/releases
- **[V]** `apple/containerization` (the Swift framework underneath) is Apache-2.0, active, no GitHub "release" objects (tags only). https://github.com/apple/containerization
- **[V]** Requirements: Apple silicon only; "designed to run on macOS 26 or later"; older macOS unsupported. https://github.com/apple/container#requirements
- **[V]** Each container is a lightweight VM. Port publishing: `-p [host-ip:]host-port:container-port[/tcp|udp]` forwards from loopback; also `--publish-socket`. https://github.com/apple/container/blob/main/docs/networking.md , https://github.com/apple/container/blob/main/docs/command-reference.md
- **[V]** Networking: `container system start` creates a vmnet network `default`; user networks via `container network create` (macOS 26+), isolated from each other. Container-to-container by name requires manual DNS setup (`sudo container system dns create <domain>`) and only works with domain-qualified names on the `default` network; **bare-hostname discovery on custom networks (Compose-style) does not work** (issue #1809 open). https://github.com/apple/container/blob/main/docs/networking.md , https://github.com/apple/container/issues/1809
- **[V]** Compose: **no built-in compose**. PR #1736 ("Add container-compose") still open and stale; issue #2217 says the project has no intent to implement compose. https://github.com/apple/container/pull/1736 , https://github.com/apple/container/issues/2217
- **[V]** Third-party `Mcrich23/Container-Compose` 1.3.1 (2026-12-09, Apache-2.0): "limited" compose. `up/down/build/pull/ps/port` partial; `run/logs/exec/start/stop/restart/config` unsupported; no multi-file/include/extends; long-form ports unsupported; network aliases ignored; DNS registration manual. https://github.com/Mcrich23/Container-Compose
- **[V]** No Docker Engine API socket is mentioned in the docs, so Docker-API tools (Pumba, Testcontainers-style libraries talking to docker.sock) do not work against it. Pumba lists only Docker/containerd/Podman. https://github.com/alexei-led/pumba
- Consequence: fine as an *optional* runtime, not the baseline. A topology with toxiproxy -> server by service name needs IPs or the DNS setup.

### 1.2 Docker Desktop / OrbStack / Colima / Podman
- **[V]** Docker Desktop: free for personal use, education, non-commercial OSS, and small businesses (<250 employees AND <$10M revenue); otherwise paid. https://docs.docker.com/subscription/desktop-license/
- **[V]** OrbStack: freelance/business/commercial use needs a per-user licence. https://docs.orbstack.dev/licensing
- **[V]** Colima: MIT, latest v0.10.3 (2026-06-04), last push 2026-10; Docker/containerd/Incus runtimes; uses the standard `docker` CLI + compose. Its own CI runs on `macos-15-intel` (i.e. not on arm64 hosted runners). https://github.com/abiosoft/colima , https://github.com/abiosoft/colima/blob/main/.github/workflows/macos-integration.yml
- **[V]** Podman: Apache-2.0, v6.2.1 (2026-11-24); repo now at `podman-container-tools/podman` (redirect from containers/podman). https://github.com/containers/podman . **[U]** `podman compose` delegates to an external compose provider; rootless networking differs from Docker.
- **Sensible default:** a plain `compose.yaml` driven by `docker compose`, with the engine being whatever the developer has (Colima as the documented free default; Docker Desktop and OrbStack work unchanged; Podman usually works). Keep the file to the common subset: short-form ports, one default network, service-name DNS, no `network_mode: host`, no `extends`. Apple `container` cannot consume the same file reliably today (see 1.1) - treat as a later spike.
- FTP caveat for all VM-based runtimes: published ports are NAT/forwarded from 127.0.0.1, so passive ports must be a fixed published range and the server must advertise 127.0.0.1 (see 3.3); active mode from container to host client is unreliable.

### 1.3 CI (GitHub Actions)
- **[V]** Hosted images now: `macos-15` (arm64), `macos-26` / `macos-latest` (arm64), `macos-15-intel`, `macos-26-intel`, plus **`xcode-27` / `xcode-27-xlarge` (arm64, macOS 27.0.1, Xcode 27.0-27.3, GA 2026-10-15)**. There is **no `macos-27` label**. https://github.com/actions/runner-images#available-images , https://github.com/actions/runner-images/issues/15397 , https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md
- **[V]** Open issue: the xcode-27 image is on macOS 27.0.1, so tests built with a 27.3 deployment target cannot run there. Relevant if the app's deployment target moves past 27.0. https://github.com/actions/runner-images/issues/15597
- **[V]** Standard arm64 macOS runner = 3 vCPU (M1); larger = M2. https://docs.github.com/en/actions/reference/runners/github-hosted-runners , https://docs.github.com/en/actions/reference/runners/larger-runners
- **[V]** GitHub docs, "Limitations for arm64 macOS runners": "Nested-virtualization is not supported due to the limitation of Apple's Virtualization Framework." https://github.com/github/docs/blob/main/data/reusables/actions/macos-runner-limitations.md
- **[V]** runner-images #13505 (request to enable Hypervisor.framework nested virt on Apple silicon runners) closed "not planned" Jan 2026; maintainers: still unavailable "for reasons beyond our control". #9460 closed likewise. https://github.com/actions/runner-images/issues/13505 , https://github.com/actions/runner-images/issues/9460
- **[U]** Whether the `xcode-27` image behaves differently (newer host hardware) - no evidence found; assume no nested virt. Spike: run `sysctl kern.hv_support` + `container system start` on `xcode-27`.
- **[V]** Service containers / container jobs require Linux (Ubuntu) runners. https://docs.github.com/en/actions/tutorials/use-containerized-services/use-docker-service-containers
- Options, ranked:
  1. **Engine as a pure Swift package tested on `ubuntu-24.04-arm` (or 26.04-arm)** with `docker compose` on the same runner (same network, Docker native, toxiproxy and Pumba/netem both work). **[V]** arm64 Linux hosted runners exist and are free for public repos. Only possible if the engine core avoids Apple-only frameworks (Network.framework, Security.framework, CFNetwork, XPC) - i.e. SwiftNIO + swift-nio-ssh/swift-crypto style stack, with the XPC layer as a thin Apple-only wrapper. This is the single biggest architecture/test coupling.
  2. **Native servers on the macOS runner** (no VM): single static binaries run fine on darwin-arm64 - toxiproxy ships `toxiproxy-server-darwin-arm64` **[V]** (https://github.com/Shopify/toxiproxy/releases/tag/v2.13.0); SFTPGo "runs on ... macOS" **[V]** (https://docs.sftpgo.com/latest/); rclone `serve sftp|ftp|webdav|s3` **[V]** (https://rclone.org/commands/rclone_serve/); SeaweedFS `weed mini`, versitygw, garage are Go/Rust binaries **[U] darwin-arm64 builds not checked**; macOS's own `/usr/sbin/sshd` on a high port with a private config **[U]**. Covers the macOS-specific code path (Network.framework, Keychain, sandbox/XPC) with real protocols, minus vsftpd/ProFTPD/OpenSSH-Linux specifics.
  3. **Self-hosted Apple-silicon Mac** (macOS 26/27) with Colima or `container`: full container matrix on the real OS. Needed for nightly matrix + XCUITest if hosted runners prove flaky.
  4. Linux runner hosting servers for a macOS runner job: jobs are separate VMs with no shared network. Would need an overlay/tunnel (Tailscale, cloudflared, ssh reverse tunnel) **[U] not verified**; latency and NAT make fault injection non-deterministic and FTP data channels painful. Not recommended.
  5. `macos-26-intel` + Colima works for containers **[V via Colima's own CI on macos-15-intel]** but the app is arm64-only; no value.

---

## 2. Server images (arm64 availability checked on Docker Hub tag API, 2026-12-27)

### 2.1 SSH / SFTP / SCP
| Image | arm64 | Status | Notes |
|---|---|---|---|
| `linuxserver/openssh-server` | **[V]** amd64+arm64 | **[V]** updated 2026-12-20, OpenSSH 10.3_p1 | env: `USER_NAME`, `PASSWORD_ACCESS`, `USER_PASSWORD`, `PUBLIC_KEY[_FILE|_DIR]`; port 2222; s6 overlay, sshd_config under `/config`. Repo GPL-3.0. https://github.com/linuxserver/docker-openssh-server |
| `atmoz/sftp` | **[V] amd64 only** (arm64 PRs #389/#450 still open) | tags rebuilt 2026-12 | MIT. Runs emulated on Apple silicon; avoid. https://github.com/atmoz/sftp/issues/381 |
| `testcontainers/sshd` | **[V]** multi-arch | 1.4.0 (2026-06) | tiny sshd for port-forward tests. https://hub.docker.com/r/testcontainers/sshd |
| `hermsi/alpine-sshd` | **[V]** amd64+arm64 | 2026-12-21 | https://hub.docker.com/r/hermsi/alpine-sshd |
| own `alpine` + `openssh-server` Dockerfile | yes | - | **Recommended**: full control of sshd_config per scenario, ~10 MB, one image with several config files selected by env/command. |

Coverage via sshd_config variants (one image, many containers/ports):
- password: `PasswordAuthentication yes`; publickey: `AuthorizedKeysFile` (ed25519, ecdsa, rsa-sha2).
- keyboard-interactive / 2FA: `KbdInteractiveAuthentication yes`, `UsePAM yes`, `AuthenticationMethods publickey,keyboard-interactive`, PAM `pam_google_authenticator.so` with a fixed secret so tests compute TOTP **[U] standard practice, package `google-authenticator-libpam` on Alpine/Debian not re-checked**. Alternative with far less setup: SFTPGo supports keyboard-interactive + TOTP natively **[V]** https://docs.sftpgo.com/latest/
- certificate auth: `TrustedUserCAKeys`, plus host certificates (`HostCertificate`) for client-side `@cert-authority` known_hosts handling.
- pure SCP: omit `Subsystem sftp` so only legacy scp (`scp -t/-f` exec) works. **[V]** OpenSSH 9.0 switched `scp` to SFTP by default, so "SCP" support in the app means the legacy rcp-style exec protocol and must be tested against a server without the subsystem. https://www.openssh.com/releasenotes.html
- chroot: `ChrootDirectory %h` + `ForceCommand internal-sftp` (root-owned chroot dir).
- ProxyJump: two containers; target only on an internal compose network, bastion on both; `AllowTcpForwarding yes` on bastion. Variants: bastion with forwarding disabled (expect clear error).
- legacy algorithms: **[V]** current OpenSSH has removed DSA entirely and disabled `ssh-rsa` (SHA-1) by default (release notes). Need a second image with old OpenSSH (old Debian/Alpine base) or re-enable via `HostKeyAlgorithms +ssh-rsa`, `KexAlgorithms +diffie-hellman-group1-sha1`, `Ciphers +aes128-cbc` where still compiled in. **[U]** arm64 availability of sufficiently old base images not checked - spike.
- host-key change: restart same container with a different `HostKey` file (or two containers behind one toxiproxy listener, switch upstream).
- Dropbear: **[V]** 2026.95 (2026-12-09), active. https://matt.ucc.asn.au/dropbear/dropbear.html , https://github.com/mkj/dropbear . **[U]** Dropbear has no built-in SFTP server (needs external `sftp-server`), making it a natural "SCP only / minimal server" target; no maintained official image found - build from Alpine `dropbear` package.
- ProFTPD `mod_sftp` as a non-OpenSSH SFTP implementation (different extension set, `SFTPAuthMethods`, `SFTPCiphers`, keyboard-interactive RFC 4256). **[V]** http://www.proftpd.org/docs/contrib/mod_sftp.html

### 2.2 FTP / FTPS
| Image | arm64 | Status | Notes |
|---|---|---|---|
| `delfer/alpine-ftp-server` (vsftpd 3.0.5) | **[V]** multi-arch | 2026-11 | `USERS`, `ADDRESS` (pasv address), `MIN_PORT`/`MAX_PORT`, arbitrary `CONF_<OPTION>` -> any vsftpd option. No licence file in repo **[V]**. https://github.com/delfer/docker-alpine-ftp-server |
| `garethflowers/ftp-server` (vsftpd) | **[V]** multi-arch | 0.10.0 (2026-12-15), MIT | `FTP_USER`, `FTP_PASS`, `PUBLIC_IP`, passive 40000-40009. https://github.com/garethflowers/docker-ftp-server |
| `fauria/vsftpd` | **[V] amd64 only**, last push 2023 | stale | avoid |
| `instantlinux/proftpd` | **[V]** multi-arch | 1.3.9f (2026-12-07) | repo Apache-2.0. https://github.com/instantlinux/docker-tools/tree/main/images/proftpd |
| `crazymax/pure-ftpd` | **[V]** multi-arch | 1.0.55 (2026-12-23), MIT | `PASSIVE_IP`, `PASSIVE_PORT_RANGE`, PureDB auth, TLS. https://github.com/crazy-max/docker-pure-ftpd |
| `stilliard/pure-ftpd` | **[V] amd64 only** | 2026-12 | avoid on arm64 |
| own Alpine `vsftpd` / `proftpd` Dockerfile | yes | - | Recommended for the option matrix; configs are tiny. |

Upstream status: **[V]** ProFTPD 1.3.9g (2026-12-17), GPL-2.0 https://github.com/proftpd/proftpd ; Pure-FTPd 1.0.55 (2026-12-21) https://github.com/jedisct1/pure-ftpd .

vsftpd options to cover (all **[V]** in https://security.appspot.com/vsftpd/vsftpd_conf.html):
- `require_ssl_reuse=YES` (default YES when SSL on): data connection must resume the control connection's TLS session. Classic client bug source; run one server with YES and one with NO.
- `implicit_ssl=YES` (port 990): needs a separate listener/container from explicit TLS.
- `pasv_min_port`/`pasv_max_port`, `pasv_address`, `pasv_addr_resolve`, `pasv_promiscuous`, `port_enable`, `connect_from_port_20`.
- Also worth variants **[U]**: `ssl_tlsv1_2/1_3` restrictions, `force_local_data_ssl=NO` (PROT C), `ascii_upload_enable`, UTF8 off, hidden dotfiles (`force_dot_files`), `use_localtime`.
ProFTPD: `TLSOptions NoSessionReuseRequired`, `UseImplicitSSL`, `TLSRenegotiate` **[V]** http://www.proftpd.org/docs/contrib/mod_tls.html ; `MasqueradeAddress`, `PassivePorts` **[V]** http://www.proftpd.org/docs/modules/mod_core.html . Pure-FTPd: `-p` passive range, `-P` forced passive IP, `--tls` **[V]** https://download.pureftpd.org/pub/pure-ftpd/doc/README .
- Active mode (PORT/EPRT): the server dials the client. From a container to a client on the macOS host this crosses the VM NAT and generally fails or needs `host.docker.internal` trickery. Test active mode only (a) in the Linux tier where client and server share a compose network, and (b) in-process against a scripted fake on loopback.
- FileZilla Server: **[V]** the official download page offers "FileZilla Server for Windows (64bit x86)" https://filezilla-project.org/download.php?type=server . **[U]** Secondary sources (Wikipedia, MajorGeeks) say 1.x also has Debian/macOS builds; the "show all" page returned 403 so not confirmed; no official container image found. Treat as transcript-fake only (its LIST/MLSD/FEAT output) unless a spike confirms a Linux build.
- IIS FTP: Windows-only, not containerisable on arm64 macOS. Simulate both of its listing styles (MS-DOS style `MM-DD-YY HH:MMAM <DIR> name` and UNIX style) with the scripted fake server; sample lines exist in the corpora in section 6.

### 2.3 S3
- **MinIO: [V]** `minio/minio` repo is **archived** (read-only), README: "THIS REPOSITORY IS NO LONGER MAINTAINED", community edition "distributed as source code only", last release tag 2025-10-15, AGPL-3.0. https://github.com/minio/minio . **[V]** `hub.docker.com/v2/repositories/minio/minio` returns 404 and `quay.io/minio/minio` requires authentication (observed 2026-12-27). Docker's blog treats MinIO as end-of-life: https://www.docker.com/blog/minio-end-of-life-how-to-stay-patched-and-audit-ready-with-docker-els/ . Do not build the suite on MinIO.
- **SeaweedFS: [V]** Apache-2.0, 4.59 (2026-12-21), very active; images amd64+arm64; `weed mini -dir=./data` runs master+volume+filer+S3+WebDAV in one process; also has SFTP. https://github.com/seaweedfs/seaweedfs
- **RustFS: [V]** Apache-2.0, 1.1.0 (2026-12-18), amd64+arm64 images; README lists FTPS/WebDAV in default build, SFTP behind a cargo feature; S3 compatibility matrix in repo. https://github.com/rustfs/rustfs . Young project - expect behavioural churn.
- **Garage: [V]** AGPL-3.0, v2.6.0 image (2026-11-24), multi-arch incl. arm64; path-style + vhost-style + presigned + multipart implemented; **bucket versioning missing; no S3 ACL/policy endpoints**. https://garagehq.deuxfleurs.fr/documentation/reference-manual/s3-compatibility/ (GitHub repo is a mirror: https://github.com/deuxfleurs-org/garage)
- **Versity S3 Gateway: [V]** Apache-2.0, v1.12.0 (2026-12-07), amd64+arm64; posix backend turns a directory into S3. https://github.com/versity/versitygw
- **Adobe S3Mock: [V]** Apache-2.0, 5.2.3 (2026-09), amd64+arm64; implements a subset of S3 for integration testing (JVM, slower start). https://github.com/adobe/S3Mock
- **LocalStack: [V]** GitHub repo **archived** (March 2026) - "consolidating into a single unified image"; free "Hobby plan for non-commercial use". Images still published (latest 2026-12-23, arm64). **[U]** whether the unified image needs an auth token. Avoid. https://github.com/localstack/localstack
- **Ceph RGW: [V]** `quay.io/ceph/ceph` v21.2.2 (2026-12-21), multi-arch manifest (2 children; **[U]** assumed amd64+arm64). Heavy (GBs, slow boot). Nightly only, if at all.
- `rclone serve s3`: **[V]** marked Experimental. https://rclone.org/commands/rclone_serve_s3/
- **Recommendation:** SeaweedFS as primary (permissive, one process, versioning/multipart), Garage or RustFS as second implementation in nightly to catch "works only on one server" assumptions (ETag formats, error XML, pagination, path vs vhost style). Real AWS S3 smoke test (weekly, secrets-gated) is the only way to verify SigV4 edge cases, region redirects, and real 503 SlowDown behaviour.

### 2.4 WebDAV
- Apache `httpd` + mod_dav: **[V]** official image multi-arch (2.4.72, 2026-12-21); class 1 and class 2 (locking) WebDAV; needs `DavLockDB`. https://httpd.apache.org/docs/2.4/mod/mod_dav.html . The reference server; also gives Basic/Digest auth and TLS client-cert variants.
- nginx: **[V]** built-in dav module only does PUT, DELETE, MKCOL, COPY, MOVE (no PROPFIND/LOCK) https://nginx.org/en/docs/http/ngx_http_dav_module.html ; `nginx-dav-ext-module` (BSD-2) adds PROPFIND/OPTIONS/LOCK/UNLOCK but **[V]** last release v3.0.0 2018, last push 2024 https://github.com/arut/nginx-dav-ext-module . Useful precisely as a quirky/partial server. Image `dgraziotin/nginx-webdav-nononsense` **[V]** arm64, updated 2026-12-10.
- `bytemark/webdav`: **[V]** amd64 only, last updated 2018 - dead.
- `hacdias/webdav`: **[V]** MIT, v6.0.2 (2026-12-26), arm64. Go x/net/webdav behaviour. https://github.com/hacdias/webdav
- `sigoden/dufs`: **[V]** arm64, v0.49.0 (2026-12-25). https://hub.docker.com/r/sigoden/dufs
- Nextcloud: **[V]** official image multi-arch, current. Heavy (PHP + DB, ~1 min init) but it is what users actually connect to (chunked upload v2, `oc:` props, quota). Nightly.
- **SFTPGo: [V]** AGPL-3.0-only, v2.8.0 (2026-12-08), arm64 images; serves SFTP, SCP, FTP/S, WebDAV, HTTP from one binary; backends local/S3/GCS/Azure/SFTP; passwords, public keys, SSH certificates, TOTP, keyboard-interactive; REST API for provisioning users per test. https://github.com/drakkan/sftpgo , https://docs.sftpgo.com/latest/
  - Licence: AGPL applies to those who modify/convey or offer the software as a network service. Running the unmodified upstream image as a separate process in dev/CI does not link into or ship with the app, so it does not conflict with the "permissive plus LGPL" dependency policy (that policy governs shipped dependencies). Same reasoning for Garage. Not legal advice; do not vendor its code or bundle the binary in the app.
- `rclone serve webdav|sftp|ftp`: **[V]** MIT, v1.76.1, arm64; handy for native-on-runner tier. https://rclone.org/commands/rclone_serve_webdav/ , https://rclone.org/commands/rclone_serve_sftp/ , https://rclone.org/commands/rclone_serve_ftp/

---

## 3. Fault injection

### 3.1 Toxiproxy
- **[V]** Shopify/toxiproxy: MIT, v2.13.0 (2026-10-14), pushed 2026-12-22; release assets include `toxiproxy-server-darwin-arm64` and `linux-arm64`; image `ghcr.io/shopify/toxiproxy` (Docker Hub `shopify/toxiproxy` frozen at 2.1.4, 2019). https://github.com/Shopify/toxiproxy
- **[V]** Toxics in README: `latency`, `down`, `bandwidth`, `slow_close`, `timeout`, `reset_peer`, `slicer`, `limit_data`, and (newer) `packet_loss`. Each toxic has `stream` upstream/downstream and `toxicity` probability. 2.13.0 added optional bearer-token auth for the HTTP API (`TOXIPROXY_AUTH_TOKEN`).
- HTTP API on :8474 - trivial to drive from Swift with URLSession/AsyncHTTPClient; no Swift client listed in README **[V]** (write ~100 lines: create proxy, add/remove toxic, enable/disable, reset).
- TCP-level only: it cannot corrupt TLS records selectively, reorder packets, or leave a truly half-open socket (peer vanished without FIN/RST).

### 3.2 Pumba, tc/netem, macOS tools
- **[V]** Pumba 1.6.0 (2026-11-05), Apache-2.0, image `gaiaadm/pumba` amd64+arm64; netem delay/loss/duplicate/corrupt/rate + iptables loss; kill/pause/stop; runtimes Docker, containerd, Podman. Needs Linux primitives; macOS binary only drives a remote VM; for Podman on macOS it must run inside the machine VM. https://github.com/alexei-led/pumba
- tc/netem inside the server container: needs `cap_add: NET_ADMIN` and `iproute2` in the image; `tc qdisc add dev eth0 root netem loss 100%` gives a real blackhole (true half-open: no FIN, no RST) which toxiproxy `timeout` only approximates. **[U]** whether the Colima/Docker Desktop/Apple `container` kernels ship `sch_netem` - spike. `iptables -A INPUT -j DROP` is the fallback. `docker pause` (SIGSTOP via cgroup freezer) is the simplest portable stall: TCP stays open, kernel ACKs, application silent.
- macOS `pfctl` + `dnctl` (dummynet) and Network Link Conditioner **[U]**: need root, are machine-global, and loopback traffic to published ports is awkward to shape. Keep for manual exploratory testing only; not for automated suites.

### 3.3 FTP data connections through a proxy
Toxiproxy proxies are static `listen -> upstream` TCP pairs; it does not rewrite PASV replies. Pattern:
1. Give the FTP server a small fixed passive range (e.g. 21100-21103; vsftpd `pasv_min_port/max_port`, ProFTPD `PassivePorts`, Pure-FTPd `-p`).
2. Set the advertised address to where the *client* reaches toxiproxy (`pasv_address=127.0.0.1` when the test runs on the host against published ports; the toxiproxy service IP when the test runs inside the compose network; ProFTPD `MasqueradeAddress`, Pure-FTPd `-P`).
3. Create one toxiproxy proxy per port with **identical port numbers**: `ftp_ctrl :2121 -> ftp:21`, `ftp_d0 :21100 -> ftp:21100`, ... Publish toxiproxy's ports, never the server's.
4. The server's PASV IP check (`pasv_promiscuous=NO`) still passes because control and data both arrive from toxiproxy's IP. EPSV needs no address at all (client reuses the control host) - prefer testing EPSV and PASV separately.
5. TLS session reuse (`require_ssl_reuse`) is unaffected: the proxy is a transparent TCP relay.
6. Apply toxics to control and data proxies independently: this is what makes "data stalls while control stays healthy" and "control dies during transfer, data completes" testable.
7. Keep the range tiny and tests on that server `.serialized`; passive-port exhaustion is itself a test case.
Second server instance published directly (no proxy) with a deliberately wrong `pasv_address` (e.g. 10.0.0.1) tests the client's "PASV returned unroutable address -> use control host" fallback.

### 3.4 Test patterns
- **Resume after drop:** `limit_data` (bytes = N) on the data/SFTP/HTTP proxy -> connection closes mid-file; assert client resumes with REST+RETR / APPE or REST+STOR (FTP), offset read/write (SFTP), `Range` GET (S3/WebDAV), remaining-parts-only for S3 multipart; final SHA-256 equals source; no duplicate bytes. Parameterise N at 0, 1, block boundary, last byte.
- **Hard reset:** `reset_peer` (timeout 0 and delayed). Assert typed error, bounded retry with backoff, no partial file left under the final name (temp name + rename policy).
- **Stall (alive but silent):** `timeout` toxic with `timeout=0` (drops data, keeps socket), or `docker pause`. Assert the client's own stall watchdog fires in seconds; the Swift Testing `.timeLimit` is only the backstop (minute granularity).
- **Half-open:** netem 100% loss / iptables DROP inside the container, or `docker network disconnect`. Assert keepalive (SSH `keepalive@openssh.com`, FTP NOOP policy, TCP keepalive) detects within the configured budget and the UI-facing state becomes "reconnecting".
- **Slow/fragmented:** `slicer` (1-byte average) on control channels - catches parsers that assume one reply per read (FTP multiline replies, SSH banner, HTTP chunk headers); `bandwidth` for progress/ETA logic; `latency` + jitter for pipelining windows.
- **Slow close:** `slow_close` to check that upload completion waits for the 226 / close confirmation rather than the local FIN.
- **Server restart mid-transfer:** `docker compose restart <svc>` (or `kill -s KILL`) at a deterministic point (after toxiproxy reports N bytes via its metrics, or after client progress callback). Assert reconnect + resume, idempotent mkdir/rename, and S3 multipart upload-ID reuse vs abort.
- **TLS failures:** dedicated containers/vhosts with expired cert, wrong SAN, self-signed, unknown CA, TLS 1.0/1.1 only, TLS 1.3 only, FTPS data channel with reuse required vs forbidden, PROT C refused, server closing without close_notify (toxiproxy `reset_peer` after handshake). Generate the PKI at fixture-build time (script with `openssl`), check certs into the test fixtures with long expiry except the deliberately expired one.
- **Host-key change:** toxiproxy proxy `ssh_swap` whose upstream is switched (PATCH proxy upstream) from `sshd_a` to `sshd_b` with different host keys between two connections; assert the mismatch is surfaced and nothing is sent post-KEX. Also: key type change (ed25519 -> rsa), host certificate vs raw key.
- **Auth edge cases:** partial success (publickey then keyboard-interactive), max-auth-tries disconnect, password expired prompt, FTP 332 ACCT, S3 clock skew (`RequestTimeTooSkewed`) by signing with an offset clock.

---

## 4. Testcontainers for Swift
- **[V]** No official Testcontainers for Swift: `testcontainers/testcontainers-swift` does not exist; the org's only route is `testcontainers-native` (C API over Testcontainers-Go, MIT, 60 stars, last push 2026-06). https://github.com/testcontainers/testcontainers-native
- **[V]** Community attempts, all tiny and young: `mridang/testcontainers-swift` (Apache-2.0, port of testcontainers-python core+compose, v1.0.15 2026-12-07, 0 stars) https://github.com/mridang/testcontainers-swift ; `Mongey/swift-test-containers` (MIT, 0.1.0 Feb 2026, supports Docker CLI **and Apple `container` CLI**, 3 stars) https://github.com/Mongey/swift-test-containers ; `dragosv/testcontainers-swift` (MIT, 0.1.0, Docker Engine API) https://github.com/dragosv/testcontainers-swift ; `cristianpalomino/testcontainers-swift` (stale since 2025-02).
- Verdict: nothing mature enough to depend on. Recommended approach:
  - `Tests/Infrastructure/compose.yaml` + `scripts/test-servers up|down|reset` (wraps `docker compose up -d --wait` with healthchecks; writes `Tests/.endpoints.env` or exports `CFM_TEST_SFTP=127.0.0.1:2201` etc.).
  - A small `TestEndpoints` type reads env; a custom `ConditionTrait` helper `.requires(.sftp)` -> `.enabled(if: TestEndpoints.sftp != nil, "server not running")`; integration suites carry `.tags(.integration, .sftp)`.
  - A `TestScoping` suite trait resets toxiproxy (`POST /reset`) and creates a unique remote working directory per test, deleting it afterwards.
  - Tests never start containers themselves: keeps `swift test` hermetic and identical between the host tier, the Linux tier and native-binary tier (only the endpoint file differs).

---

## 5. Swift Testing in the current toolchain
- **[V]** Xcode 27 ships Swift 6.4. https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes . swift-testing latest tag `swift-6.4.4-RELEASE` (2026-12-16). https://github.com/swiftlang/swift-testing
- Feature availability (**[V]** from proposal headers in https://github.com/swiftlang/swift-evolution/tree/main/proposals/testing):
  - 6.0: `@Test`, `@Suite`, `#expect/#require`, parameterised tests (`arguments:`), tags, `.enabled(if:)`/`.disabled()`, `.bug()`, `.timeLimit(.minutes(n))` - **minute granularity only (ST-0004)**, `.serialized` (ST-0003), `withKnownIssue`, `confirmation`.
  - 6.1: ranged confirmations (ST-0005), `#expect(throws:)` returns the error (ST-0006), **test scoping traits** (`TestScoping`, ST-0007) - the setup/teardown hook for per-test proxies and temp dirs.
  - 6.2: **exit tests** `#expect(processExitsWith:)` (ST-0008; macOS/Linux, unavailable on some platforms), **attachments** (ST-0009), `ConditionTrait.evaluate()` (ST-0010), issue-handling traits `compactMapIssues/filterIssues` (ST-0011).
  - 6.3: exit-test value capture (ST-0012), issue severity `.warning` (ST-0013), image attachments (ST-0014/15/17), **`Test.cancel()`** (ST-0016) - runtime skip when a server turns out to be unavailable, `SourceLocation.filePath`.
  - 6.4: XCTest interop (ST-0021), `CustomTestReflectable`, `Transferable` attachments (ST-0023), **test-case repetition incl. `swift test --maximum-repetitions/--repeat-until` (ST-0024)** - flake hunting, tags/bugs/time-limit metadata in JSON event stream (ST-0019).
  - **6.5 (not in Xcode 27): `swift test --filter tag:integration` / `--skip tag:...` (ST-0025)**, TaskLocal test trait (ST-0026), `#sourceLocation` macro. Until 6.5: select subsets by regex (`swift test --filter 'Integration\.SFTP'` - encode tier/protocol in suite names) or via Xcode test plans.
- Parallelism: **[V]** tests run in parallel in one process by default; `.serialized` on a suite serialises that suite and its children only. https://github.com/swiftlang/swift-testing/blob/main/Sources/Testing/Testing.docc/Parallelization.md . Different serialized suites still run concurrently with each other, so any shared mutable resource (one toxiproxy proxy, one FTP passive range) must be owned by exactly one serialized suite, or use per-suite proxies/ports. `swift test --no-parallel` is the blunt fallback **[U]**.
- Attachments: attach protocol transcripts (FTP control log, SSH debug log, HTTP exchange) and toxiproxy state on failure.
- Exit tests: verify precondition/crash paths (e.g. corrupt journal on resume) without killing the runner; also for helper-process behaviour.
- Xcode test plans: **[V]** release notes mention test plan tag handling, a Swift Testing/XCTest interoperability setting, and that Test Repetition Mode now repeats individual Swift Testing cases. Plans: `Unit` (default), `Integration` (env vars for endpoints), `Nightly`, `UI`.
- UI automation: XCUITest (XCTest-based; Swift Testing has no UI-automation API) drives AppKit apps through accessibility; **[V]** Xcode 27 adds test-plan crash-severity control for UI tests and `XCUIVoiceOverService`. **[V]** open runner issue: window captures omit WKWebView pixels on the xcode-27 image (#15565). **[U]** AppKit specifics from experience: set `accessibilityIdentifier` on NSTableView/NSOutlineView rows and toolbar items; drag-and-drop between panes, context menus and Finder/Share extensions are the flaky areas; hosted runners need no TCC grants for XCUITest itself but file-access prompts (Desktop/Documents, removable volumes) must be avoided by testing inside a temp container or pre-granted on self-hosted.

---

## 6. In-process fakes vs real servers
Recommended split:
1. **Pure unit (no sockets):** parsers and state machines fed bytes - FTP reply parser (multiline, `150`/`226` ordering, IPv6 EPSV), LIST/MLSD/MLST parsers, PASV/EPSV parsing, SFTP packet codec, SCP control-line protocol, S3 XML + SigV4 canonical request vectors, WebDAV multistatus XML, path normalisation/escaping, resume journal. Parameterised over corpus files. Thousands of cases, < 10 s.
2. **Scripted transcript servers (in-process, loopback):** a tiny NIO-based "expect/send" server replaying a transcript with injected delays/fragmentation/abrupt close. For things no real server will do on demand: FileZilla Server/IIS/VMS/z/OS/Netware greetings and listings, servers lacking FEAT/MLSD/SIZE/REST, broken PASV address, 421 mid-transfer, active mode on loopback, HTTP 503 SlowDown/`Retry-After`, S3 multipart error XML with 200 status, WebDAV servers without `DAV:` header. Prior art: basic-ftp's `MockFtpServer.js`/`SocketMock.js` **[V]** https://github.com/patrickjuchli/basic-ftp/tree/master/test ; embeddable real-ish servers for comparison: `fclairamb/ftpserverlib` (Go, MIT) **[V]**, `pyftpdlib` (MIT) **[V]** https://github.com/giampaolo/pyftpdlib .
3. **Integration against containers:** behaviour that depends on real implementations - auth methods, TLS session reuse, chroot semantics, rename-over-existing, symlinks, permissions, large files, unicode/NFC-NFD names, timestamps (MFMT/utime), server-side copy, quotas.
4. **Fault tier:** the 3.4 patterns through toxiproxy.
5. **Nightly matrix:** second/third implementation per protocol, legacy-crypto image, Nextcloud, Ceph RGW (optional), soak (10k small files, 5 GB file), repetition runs for flake detection; weekly real-AWS smoke.

FTP LIST corpora (check each file's header before copying data):
- Apache Commons Net parser tests - **Apache-2.0** **[V]**: Unix, NT, VMS, OS/2, OS/400, MVS, Netware, MacOS Peter, Enterprise Unix, MLSx. https://github.com/apache/commons-net/tree/master/src/test/java/org/apache/commons/net/ftp/parser - best permissive source.
- FluentFTP - **MIT** **[V]**: parsers for Unix, Windows/IIS, VMS, IBM z/OS, OS/400, NonStop, MLSD + `ParserTests.cs`. https://github.com/robinrodricks/FluentFTP/tree/master/FluentFTP/Helpers/Parsers
- basic-ftp - **MIT** **[V]**: `parseListSpec.js` (Unix, DOS, MLSD samples). https://github.com/patrickjuchli/basic-ftp/blob/master/test/parseListSpec.js
- jlaffaye/ftp (Go) - **ISC** **[V]**: `parse_test.go`. https://github.com/jlaffaye/ftp/blob/master/parse_test.go
- curl - **curl licence (MIT-like)** **[V]**: `lib/ftplistparser.c` + tests 574-576, 1113, 1114, 1162, 1163 with LIST fixtures. https://github.com/curl/curl/tree/master/tests/data
- Cyberduck - **GPL-3.0** **[V]**: very broad parser tests (Filezilla, Freebox, HP Tru64, Microsoft, Netware, OpenSolaris, Rumpus, Stingray, Trellix, Webstar, EPLF, AXSPort). https://github.com/iterate-ch/cyberduck/tree/master/ftp/src/test/java/ch/cyberduck/core/ftp/parser - use as a checklist of formats; do not copy code. (Raw server output lines are facts, but keep provenance clean: re-capture or take from permissive sources.)
- Mozilla `ParseFTPList.cpp` (historically the widest format catalogue, MPL) - **[V] no longer in the current Firefox tree** (path 404 in mozilla-firefox/firefox; FTP was removed); available only in history **[U]**.
- D. J. Bernstein `ftpparse.c` and EPLF spec **[U]** (licence is non-standard; reference only). RFC 3659 for MLSD/MLST facts.
- Own captures: record LIST/MLSD/FEAT/SYST from every container in the matrix into `Fixtures/listings/<server>-<version>.txt` via a `record` script; these are ours and track real versions.

---

## 7. Local filesystem test techniques
(**[U]** for this whole section: from macOS man pages/experience, not re-verified online; `man hdiutil`, `man diskutil`, `man mount`, `man chflags`, `man clonefile`.)
- Disk images per filesystem, created in a suite-level fixture and detached in teardown:
  `hdiutil create -size 64m -fs APFS -volname T -type SPARSE -nospotlight /tmp/x` ; `-fs "Case-sensitive APFS"`, `-fs HFS+J`, `-fs "Case-sensitive HFS+"`, `-fs ExFAT`, `-fs "MS-DOS FAT32"`; `hdiutil attach -nobrowse -mountpoint <tmp>` (`-nobrowse` keeps Finder/Spotlight away), `hdiutil detach -force`. No root needed. Encrypted APFS via `-encryption -stdinpass` for locked-volume cases.
- Matrix to cover: case sensitivity collisions (`a.txt` vs `A.txt` copy to insensitive volume), Unicode normalisation (APFS normalisation-insensitive vs HFS+ NFD-storing), xattrs/resource forks/Finder tags (AppleDouble `._` files on exFAT/FAT), 4 GB limit on FAT32, timestamp granularity (FAT 2 s, exFAT 10 ms, APFS ns), no POSIX permissions/symlinks/hardlinks on exFAT, invalid filename characters and trailing dots/spaces.
- Clone verification (APFS): after copy, confirm `clonefile`-based copy by (a) volume free space (`URLResourceKey.volumeAvailableCapacityKey`) unchanged within tolerance for a large file, (b) `fcntl(F_LOG2PHYS_EXT)` physical extents equal for source and destination, and/or (c) `ATTR_CMNEXT_CLONEID` via `getattrlist` / `URLResourceKey.mayShareFileContentKey`. Cross-volume and non-APFS must fall back to byte copy - assert via free-space delta. Small image sizes make (a) sharp.
- Read-only volume: `hdiutil attach -readonly` (or `diskutil mount readOnly`); expect `EROFS`. Full volume: 8 MB image filled -> `ENOSPC` mid-copy; assert cleanup of partial file.
- Permission denied without root: `chmod 000` dir/file; `chflags uchg` (user-immutable -> `EPERM` on delete/rename/write); ACL `chmod +a "everyone deny delete"`; directory without `x`. Run tests as normal user (root bypasses these). TCC-protected locations (Desktop, Documents, removable volumes) cannot be exercised deterministically in CI - isolate that logic behind a seam and test manually/UI tier.
- Disappearing volume: `hdiutil detach -force` during a copy -> `ENXIO/EIO`; stand-in for unplugged disks.
- Special files: symlink loops, dangling symlinks, hard links, FIFOs (`mkfifo`), sockets, sparse files (`ftruncate` then check `st_blocks`), 255-byte names, deep paths > PATH_MAX, files with data-less (iCloud) placeholders (manual).
- FSEvents: tests on a private temp dir or mounted image; create stream with file-level events and a short latency (e.g. 0.05 s); wrap callbacks in an `AsyncStream` and use `confirmation`/await with an explicit timeout; call `FSEventStreamFlushSync` before asserting; assert on *eventual directory state* rather than exact event sequences (events coalesce; atomic-save shows as rename; `MustScanSubDirs`/`RootChanged`/history-done flags need explicit tests by renaming the watched root). Resolve `/tmp` -> `/private/tmp` and `/var` -> `/private/var` before comparing paths. Mark suite `.serialized` and give generous backstop time limits; these are the classic flaky tests on loaded CI VMs.

---

## 8. Recommended test architecture

| Layer | What | Where it runs | When | Est. duration (estimate, not measured) |
|---|---|---|---|---|
| L0 Unit | parsers, codecs, signing vectors, listing corpus, path logic, resume journal | `swift test` on macOS (Xcode 27) and Linux | every push/PR | 10-30 s |
| L1 Transcript fakes | scripted in-process servers on loopback (FTP dialect zoo, active mode, HTTP error injection) | macOS + Linux | every PR | 30-90 s |
| L2 Local FS | hdiutil images, permissions, clone, FSEvents | macOS only (`xcode-27` runner) | every PR | 1-2 min |
| L3 Integration core | one server per protocol: Alpine sshd (3-4 configs), vsftpd (explicit TLS + implicit + reuse on/off), SeaweedFS, Apache mod_dav, SFTPGo | Linux arm64 runner with `docker compose` (engine as pure Swift package); locally on Mac via Colima/Docker Desktop/OrbStack | every PR | 3-6 min incl. image pulls (cache images) |
| L3m macOS smoke | same tests, subset, against native binaries (SFTPGo/rclone/weed + toxiproxy darwin-arm64, system sshd) | `xcode-27` hosted runner | every PR or merge to main | 2-4 min |
| L4 Fault | toxiproxy scenarios (resume, reset, stall, slicer, restart, host-key swap, TLS failures) | Linux arm64 runner; locally on Mac | PR for touched protocol, all on main | 5-10 min |
| L5 Nightly matrix | ProFTPD (mod_tls, mod_sftp), Pure-FTPd, Dropbear, legacy-OpenSSH, nginx-dav-ext, hacdias, Nextcloud, Garage, RustFS, versitygw, netem half-open, soak/large files, `--repeat-until fail` flake hunt | Linux arm64 runner (+ self-hosted Mac when available) | nightly | 30-60 min |
| L6 UI / E2E | XCUITest on the app (panes, transfers queue, conflict dialogs) against L3m servers; XPC helper lifecycle | `xcode-27` runner or self-hosted Mac | merge to main / nightly | 10-20 min |
| L7 Real cloud | AWS S3 (and one hosted WebDAV) smoke | secrets-gated job | weekly / pre-release | 2-5 min |

Mechanics:
- One `compose.yaml` (profiles: `core`, `fault`, `nightly`), all client access through toxiproxy listeners so the fault tier needs no different endpoints; healthchecks + `up --wait`.
- Endpoints via env file; `.enabled(if:)` traits skip cleanly when absent; suite names encode tier+protocol for `--filter` until Swift 6.5 tag filtering.
- Own minimal Dockerfiles for sshd/vsftpd/proftpd/dropbear (Alpine arm64) instead of third-party convenience images where config control matters; pin by digest; Renovate/Dependabot to bump.
- Record listings and transcripts from L3 as fixtures for L0/L1.

## 9. Top risks and spikes
1. **Engine portability to Linux** decides whether L3/L4 can run on hosted CI at all. If the engine uses Network.framework/Security.framework directly, hosted macOS runners cannot run containers (nested virt unsupported) and you are left with native-binary servers or a self-hosted Mac. Spike (1-2 days): build the engine package skeleton on `ubuntu-24.04-arm` with the candidate SSH/TLS stack; decide the abstraction seam for TLS/trust evaluation and Keychain.
2. **`xcode-27` hosted image**: only macOS 27 option, on 27.0.1, 3-core M1, no nested virt assumed. Spike: run L0-L2 + native-binary L3m there; check deployment-target constraint (#15597) and timing variance; probe `kern.hv_support`.
3. **FTP through NAT + proxy** (passive range, advertised address, TLS reuse, active mode). Spike: compose with vsftpd behind toxiproxy on Colima; prove PASV, EPSV, FTPS-with-reuse and a `limit_data` resume from a host-side client; confirm active mode only in-network.
4. **Flakiness of timing-based fault tests** on 3-4 core runners. Mitigate: deterministic triggers (byte counts, proxy state changes) not sleeps; client timeouts injectable and short in tests; `.timeLimit` as backstop only; nightly repetition runs to quantify.
5. **S3 fidelity**: no MinIO; SeaweedFS/Garage/RustFS each deviate from AWS (Garage: no versioning/ACLs). Spike: run the planned S3 operation set against SeaweedFS + one other + real AWS and diff behaviours (ETags, error codes, list pagination, multipart limits).
6. **Legacy SSH algorithms / old servers**: modern OpenSSH images cannot offer DSA or (by default) ssh-rsa/SHA-1. Spike: find/build an arm64 image with OpenSSH 7.x or configure ProFTPD mod_sftp/Dropbear for old kex/ciphers; decide which legacy algorithms v1 supports at all.
7. **Apple `container` as dev runtime**: attractive (no licence, native) but no compose, manual DNS, no Docker API. Spike (half day): script the core topology with `container run` + IPs, or try Mongey/swift-test-containers / Container-Compose; otherwise document Colima as the default.
8. **netem availability** in the dev VM kernels for true half-open tests. Spike: `tc qdisc add ... netem` in Colima, Docker Desktop, OrbStack; fall back to iptables DROP / `docker network disconnect`.
9. **Third-party image drift** (stale/amd64-only images: atmoz/sftp, fauria/vsftpd, stilliard/pure-ftpd, bytemark/webdav). Mitigate with own Dockerfiles and digest pinning.
10. **XCUITest on AppKit dual-pane UI** (drag and drop, outline views, extensions) and TCC prompts on CI. Spike: one end-to-end UI test (connect -> upload -> conflict dialog) on `xcode-27` before committing to a UI-test budget.

## Could not verify
- FileZilla Server non-Windows builds (official "show all" page returned 403; main page lists Windows only).
- Nested-virtualisation behaviour specifically on the `xcode-27` image; cross-runner tunnelling options; Lima/Colima nested-virt requirements (Lima doc page not found at the guessed URL).
- LocalStack unified image auth requirement; Ceph image architectures; darwin-arm64 binaries for SeaweedFS/Garage/versitygw; netem in VM kernels; old-OpenSSH arm64 base images; PAM google-authenticator packaging.
- Section 7 and the AppKit/XCUITest practice notes are from experience/man pages, not re-checked online.
- MinIO Docker Hub removal is inferred from the registry API 404 plus secondary articles, not from a MinIO announcement.
