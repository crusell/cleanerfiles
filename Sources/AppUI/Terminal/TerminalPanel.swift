import AppCore
import AppKit
import PaneUI
import SwiftUI
import TerminalUI
import VFS

/// The Terminal tab of the bottom panel (design-spec.md section 16.2).
struct TerminalPanel: View {
    let window: WindowModel

    var body: some View {
        VStack(spacing: 0) {
            TerminalHeader(window: window)
            Divider()
            if let session = window.terminal {
                if case .ended(let ending) = session.state {
                    EndedBanner(ending: ending) { window.terminals?.reconnect(session) }
                }
                if let screen = session.screen as? any TerminalHosting {
                    TerminalRepresentable(
                        screen, label: String(localized: "terminal.title", bundle: .module),
                        hasFocus: window.bottomPanelHasFocus,
                        route: { [weak window] in window?.route($0) ?? .terminal },
                        onFocusChange: { [weak window] in window?.bottomPanelHasFocus = $0 }
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .textBackgroundColor))
                }
            } else {
                TerminalEmptyState(serverWithoutShell: serverWithoutShell)
            }
        }
    }

    private var serverWithoutShell: String? {
        guard window.state(of: .openTerminalHere).disabledReason == .noShell,
            let id = window.pane(window.activePane).currentTab.location.fileSystem.connectionID
        else { return nil }
        return window.remote?.connection(id)?.name
    }
}

extension WindowModel {
    /// Show Terminal leaves the terminal, and the keys of the tabs change between its sessions.
    fileprivate func route(_ event: NSEvent) -> TerminalKey {
        guard let chord = KeyChord(event) else { return .terminal }
        func isChord(of command: Command) -> Bool { settings.shortcuts.chords(for: command).contains(chord) }
        if isChord(of: .showTerminal) { return .menu }
        // With ⌘ it belongs to the menus.
        guard !chord.modifiers.contains(.command) else { return .terminal }
        let step = isChord(of: .showNextTab) ? 1 : isChord(of: .showPreviousTab) ? -1 : 0
        guard step != 0 else { return .terminal }
        showTerminalSession(by: step)
        return .done
    }
}

private struct TerminalHeader: View {
    let window: WindowModel

    var body: some View {
        HStack(spacing: 10) {
            PanelTabs(window: window)
            if let session = window.terminal {
                TerminalBadge(session: session)
                // Where the shell started; where it is now only the shell knows.
                Text(VisibleName.isolated(session.folder.typed)).font(.body.monospaced())
                    .foregroundStyle(.secondary).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let terminals = window.terminals, let session = window.terminal {
                FollowToggle(session: session)
                let sessions = terminals.sessions(in: window.id)
                if sessions.count > 1 { picker(of: sessions, in: terminals, shown: session) }
                button("terminal.close", "trash") { window.closeTerminal() }
            }
            button("terminal.new", "plus") { window.perform(.openTerminalHere) }
                .disabled(!window.state(of: .openTerminalHere).isEnabled)
            button("panel.close", "xmark") { window.bottomPanel.tab = nil }
        }
        .controlSize(.small)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    private func picker(
        of sessions: [TerminalSession], in terminals: TerminalSessionModel, shown: TerminalSession
    ) -> some View {
        Picker(
            selection: Binding {
                shown.id
            } set: { id in
                if let session = sessions.first(where: { $0.id == id }) { terminals.show(session) }
            }
        ) {
            ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                Text(verbatim: "\(index + 1): \(VisibleName.isolated(session.name))").tag(session.id)
            }
        } label: {
            Text("terminal.sessions", bundle: .module)
        }
        .labelsHidden()
        .fixedSize()
    }

    private func button(
        _ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(title, bundle: .module)
            } icon: {
                Image(systemName: symbol)
            }
            .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(Text(title, bundle: .module))
    }
}

private struct FollowToggle: View {
    @Bindable var session: TerminalSession

    private var isPossible: Bool { session.hasShellIntegration && session.state == .running }

    var body: some View {
        Toggle(isOn: $session.followsPane) { Text("terminal.follow", bundle: .module) }
            .toggleStyle(.checkbox)
            .disabled(!isPossible)
            .help(Text(isPossible ? "terminal.follow.help" : "terminal.follow.unavailable", bundle: .module))
    }
}

private struct TerminalBadge: View {
    let session: TerminalSession

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(colour).accessibilityLabel(Text(state, bundle: .module))
            Text(VisibleName.isolated(session.name))
        }
        .accessibilityElement(children: .combine)
    }

    // The shape differs too, for those who cannot tell the colours apart.
    private var symbol: String {
        switch session.state {
        case .opening: "circle.dotted"
        case .running: "circle.fill"
        case .ended: "circle"
        }
    }

    private var colour: Color {
        switch session.state {
        case .opening: .orange
        case .running: .green
        case .ended: .secondary
        }
    }

    private var state: LocalizedStringKey {
        switch session.state {
        case .opening: "terminal.state.opening"
        case .running: "terminal.state.running"
        case .ended: "terminal.state.ended"
        }
    }
}

/// The screen below it can still be read and copied from.
private struct EndedBanner: View {
    let ending: TerminalSession.Ending
    let reconnect: () -> Void

    var body: some View {
        HStack {
            Label {
                Text(text, bundle: .module)
            } icon: {
                Image(systemName: ending == .exited ? "info.circle" : "exclamationmark.triangle")
            }
            Spacer(minLength: 0)
            Button(action: reconnect) { Text("terminal.reconnect", bundle: .module) }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background((ending == .exited ? Color.secondary : .red).opacity(0.15))
    }

    private var text: LocalizedStringKey {
        switch ending {
        case .exited: "terminal.ended.exited"
        case .connectionLost: "terminal.ended.connectionLost"
        case .failed: "terminal.ended.failed"
        }
    }
}

private struct TerminalEmptyState: View {
    /// The name of the server in the active pane, if it offers no shell.
    let serverWithoutShell: String?

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "apple.terminal")
        } description: {
            Text(serverWithoutShell == nil ? "terminal.empty.text" : "terminal.noShell.text", bundle: .module)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var title: String {
        guard let serverWithoutShell else { return String(localized: "terminal.empty.title", bundle: .module) }
        return String(localized: "terminal.noShell.title \(VisibleName.isolated(serverWithoutShell))", bundle: .module)
    }
}

/// Transfers and Terminal, at the leading edge of the header of both.
struct PanelTabs: View {
    let window: WindowModel

    var body: some View {
        Picker(
            selection: Binding {
                window.bottomPanel.tab ?? .transfers
            } set: {
                // As the commands do, but a click on the tab that shows leaves it.
                if $0 != window.bottomPanel.tab { window.perform($0 == .terminal ? .showTerminal : .showTransfers) }
            }
        ) {
            Text("transfers.title", bundle: .module).tag(BottomPanelState.Tab.transfers)
            Text("terminal.title", bundle: .module).tag(BottomPanelState.Tab.terminal)
        } label: {
            Text("panel.tabs", bundle: .module)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}
