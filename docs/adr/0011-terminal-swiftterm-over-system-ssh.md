# 0011: SwiftTerm terminal over the shared ControlMaster

## Status

Accepted, 2026-12-28, amended the same day after spike S1 (passed with changes: decisions 2 and 3).

## Context

The product includes a built-in SSH terminal ([architecture.md](../architecture.md) section 1).
A local shell is out of scope for v1.

A terminal needs two parts.
The first is a terminal emulator: a view that interprets the escape sequences programs send and draws the screen.
The second is a remote shell attached to a pseudo-terminal (pty), the kernel device that makes a program believe it is talking to a real terminal.

The SSH transport already keeps one authenticated ControlMaster process per connection ([ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md)).
Any further `ssh` process that is given the ControlPath socket opens a channel on that link without authenticating again.

The UI is AppKit panes in a SwiftUI shell, and only the app process draws UI ([architecture.md](../architecture.md) section 2).
XPC carries control messages and small payloads only, so terminal bytes should not cross it.

## Decision

1. The terminal emulator is SwiftTerm (MIT), added through SwiftPM and wrapped by the `TerminalUI` module.
2. It runs in the app process, on a pty whose child process is `/usr/bin/ssh -tt -o ControlPath=<path> <host>`. The pty is the child's controlling terminal (`forkpty`).
3. The engine supplies the argument list through the `openTerminalInfo(ConnectionID)` request. The list repeats the options the ControlMaster was started with that matter to a mux client (the generated `-F` file, the port and the user), so the terminal reaches the same master. It also carries `ControlMaster=no`, `ProxyCommand=/usr/bin/false`, `BatchMode=yes`, `StrictHostKeyChecking=yes` and `ForwardAgent=no`, as [security.md](../security.md) section 8 requires, so that the terminal fails instead of authenticating by itself when the ControlMaster has gone.
4. Because the session rides on the engine's ControlMaster, opening a terminal needs no second authentication and no host-key prompt.
5. The terminal is available only for SSH connections (SFTP and legacy SCP). For other protocols the command is disabled.
6. The engine cannot see the app's terminal processes. The app therefore sends `terminalOpened(ConnectionID)` and `terminalClosed(ConnectionID)`, and a connection is exempt from idle disconnect between the two, so the ControlMaster is not closed under a terminal ([protocols.md](../protocols.md) section 2.3).
7. The start command brings the shell integration for bash along in the environment, as a `PROMPT_COMMAND` that runs once after the login files ([ui.md](../ui.md) section 9.7). Nothing is written on the server.
8. libghostty is rejected for now and will be reconsidered when the full library has versioned releases.

## Alternatives rejected

- **libghostty (full embeddable terminal)**: Ghostty is MIT-licensed and fast, but only its parser and state core (`libghostty-vt`) has versioned releases. A versioned, stable API for the full terminal with renderer is **unverified**, and the project's wording suggests it does not exist yet. The available SwiftPM package is a third-party prebuilt binary that tracks unversioned builds; we would have to trust it or rebuild it with a Zig toolchain.
- **`libghostty-vt` plus our own renderer**: writing and maintaining a terminal renderer, selection, scrollback and accessibility is far outside the product's focus.
- **A terminal session opened by a library SSH implementation in the engine, with bytes sent over XPC**: this needs an SSH library (rejected in ADR 0005) and puts interactive keystrokes and screen output on the XPC channel, against the rule that XPC carries control messages only.
- **Running the pty in the engine**: the same XPC cost, with no benefit, because the app can reach the ControlPath socket directly.
- **A separate `ssh` connection for the terminal**: a second authentication, a second host-key check and a second set of prompts for something the ControlMaster gives for free.
- **Shell integration from a file on the server**, or with `--rcfile`, `ENV` or `ZDOTDIR`: each needs a file there, or makes bash something other than a login shell. So zsh gets none from us.
- **A second login shell after the first, to get back to the folder**: aliases, functions and a `PS1` that is not exported are lost.
- **Typing the `cd` or the integration into the shell**: it shows on the screen and in the history.
- **Opening Terminal.app or another external terminal**: not a built-in terminal, and it cannot follow the active pane.

## Consequences

Good:

- No second authentication. The terminal opens at once on an established connection.
- The remote side is real OpenSSH on a real pty, so window resizing, signals, colours and full-screen programs behave as in the user's own terminal.
- SwiftTerm is pure Swift, an AppKit view, in Swift 6 language mode, with no binary blob. It is used in shipping SSH clients.
- Terminal bytes never cross XPC.
- A crash of the terminal view cannot affect transfers, which live in the engine.

Bad:

- The terminal lives and dies with the ControlMaster. When the connection drops or the engine restarts, every terminal session ends and its remote programs receive a hang-up. Reconnection does not restore them.
- Each terminal uses one of the server's sessions per connection (OpenSSH default `MaxSessions` 10), in competition with transfer sessions.
- The app process starts `/usr/bin/ssh` itself, so the app, and not only the engine, must be able to reach the ControlPath socket. Both run as the same user without sandbox, so this holds for v1; it would not hold in a sandboxed build.
- No terminal for FTP, S3 or WebDAV connections, and no local shell in v1.
- bash stays where its login files leave it if one of them replaces `PROMPT_COMMAND`, and so do other shells. The new value is then in the environment of what bash starts, which it is not after an ordinary login. In bash, a login file that sets `PROMPT_COMMAND` only when it is empty finds ours and sets nothing (by our reading the system files of Red Hat do this for the window title; not tested), and a DEBUG trap hears of a few commands of ours at the start.
- SwiftTerm becomes a dependency to track: it had 111 open issues and pull requests when checked. Its performance comparison with Ghostty is self-reported.
- SwiftTerm 1.99.6 tells assistive apps nothing (checked in its source, 2027-01-02). `TerminalUI` adds a text area with the text, the selection and their lengths; VoiceOver has not been tried.

## Spikes

- **S1**: as part of the SSH transport spike, start `/usr/bin/ssh -tt` from the app on a pty through the engine's ControlPath and confirm that it opens without a prompt, resizes correctly and ends cleanly when the ControlMaster exits. If S1 forces the libssh fallback of ADR 0005, there is no ControlPath to share: the terminal would then need its own `ssh` process with its own authentication through `cfm-askpass`, and this ADR would be revised.

Details: [protocols.md](../protocols.md) section 13.

## Spike result

**S1, 2026-12-28: passed with changes.** `/usr/bin/ssh -tt`, started by the app on its own pty, opened over the engine's ControlMaster without a prompt, followed a window-size change and ended with status 255 when the master stopped.

- The pty must be the controlling terminal. With `posix_spawn` instead of `forkpty` the size change never arrived.
- `BatchMode=yes` does not keep the terminal from logging in by itself: without a master, and with a usable key, the command ran. This also happens when the server refuses another session. With `ProxyCommand=/usr/bin/false` it fails with 255 in both cases.

Not tested: a Developer ID build, sleep and wake. The rest is in [ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md), "Spike result".

## Dependency check

2027-01-02, SwiftTerm 1.99.6, commit `2ac12e98beadedc67cd56e622285a38f369075b8`:

| Package in its manifest | Licence | With us |
|---|---|---|
| SwiftTerm | MIT | Linked into the app |
| apple/swift-argument-parser 1.8.2 | Apache-2.0 | In `Package.resolved`, for SwiftTerm's own `termcast` tool; not linked |
| tayloraswift/swift-png | not checked | Not fetched: only for the trait `PortableGraphics`, which we turn off |
| swiftlang/swift-docc-plugin | not checked | Not fetched: no target uses it |

Its licence text is in the app as `Contents/Resources/SwiftTerm-LICENCE.txt`, put there by `scripts/bundle.sh`.

A build plugin of SwiftTerm runs a small generator at each build, which writes its version and terminal description as source code.

The view calls its delegate on the main actor, also for output that is fed from another thread. Clipboard access has two ways in: OSC 52, which asks the delegate, and the Kitty protocol (OSC 5522), which uses the general pasteboard unless the delegate says that it has no such capability, or writes the content itself. Ours answers no read, and writes text itself if the user allows it.

## Sources

All checked 2026-12-27 in [research/ssh.md](../research/ssh.md) (section 11).

- SwiftTerm 1.99.6 (2026-12-08), MIT: https://github.com/migueldeicaza/SwiftTerm
- SwiftTerm package manifest (tools 6.2, Swift 6 language mode, macOS 11+): https://raw.githubusercontent.com/migueldeicaza/SwiftTerm/main/Package.swift
- Ghostty 1.4.0 release notes (2026-10-27): https://ghostty.org/docs/install/release-notes
- Ghostty repository and libghostty packaging notes: https://github.com/ghostty-org/ghostty , https://github.com/ghostty-org/ghostty/blob/main/PACKAGING-LIBGHOSTTY.md
- `libghostty-vt` (latest tag vt-1.1.0): https://lib.ghostty.org/vt/
- Third-party libghostty SwiftPM package: https://github.com/Lakr233/libghostty-spm
- **Unverified**: a versioned, stable API for the full libghostty; SwiftTerm's benchmark figures (self-reported).
