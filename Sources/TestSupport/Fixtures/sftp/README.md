# SFTP version 3 packet fixtures (spike S4)

- `vectors.json`: 61 hand-written packets, written by `make-vectors.py` from the packet layouts, not by our codec. `hex` is the whole packet with its length prefix, `direction` is `c2s` or `s2c`, `error` is the decoding error to expect. In `largest-allowed-packet-header-only` and `stream-ends-in-packet` the stream ends within a packet: `truncated` then means that there is no whole packet yet, which is not a failure of the decoder.
- `<server>-<client>.{c2s,s2c}.bin`: raw streams of whole packets, one file per direction, recorded on 2026-12-28 by `capture.sh`. Request ids match the two files of a pair.
  - Servers: `openssh10.0` (Debian 13, OpenSSH_10.0p2, `sftp-server`), `sftpgo2.7` (SFTPGo 2.7.6 in portable mode).
  - Clients: `openssh` (`/usr/bin/sftp` of macOS 27.2, OpenSSH_10.5p1, one batch of about 20 commands), `spike-get` and `spike-put` (our codec).
- The content is generated; no real user names, hosts or paths.
- `make-vectors.py` and `capture.sh` belong to the throwaway code of spike S4 and are not in the repository. The files here are the reference; ADR 0005, section "Spike result", describes the spike.
