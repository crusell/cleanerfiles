import AppCore
import SwiftUI
import VFS

/// One saved connection: its protocol, its name, the star of a favourite and what it is doing.
struct ConnectionRow: View {
    let connection: ConnectionSpec
    let status: ConnectionListTexts.Status
    let isBusy: Bool
    let toggleFavourite: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: ConnectionListTexts.symbol(connection.protocol))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: VisibleName.isolated(connection.name)).lineLimit(1)
                Text(verbatim: ConnectionListTexts.detail(connection))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: toggleFavourite) {
                Image(systemName: connection.isFavourite ? "star.fill" : "star")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(favouriteTitle)
            .help(favouriteTitle)
            Image(systemName: status.symbol)
                .foregroundStyle(colour)
                .symbolEffect(.pulse, isActive: isBusy && !reducesMotion)
                .accessibilityLabel(status.text)
                .help(status.text)
        }
    }

    private var favouriteTitle: String {
        ConnectionListTexts.text(
            connection.isFavourite ? "connections.favourite.remove" : "connections.favourite.add")
    }

    /// The symbol already tells the states apart.
    private var colour: Color {
        switch status.symbol {
        case "checkmark.circle.fill": .green
        case "circle.dotted", "arrow.triangle.2.circlepath": .orange
        case "exclamationmark.triangle.fill": .red
        default: .secondary
        }
    }
}
