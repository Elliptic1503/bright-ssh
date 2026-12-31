import SSHineCore
import SwiftUI

extension ServerState {
    /// Each state has its own outline as well as its own colour.
    var symbol: String {
        switch self {
        case .online: "checkmark.circle.fill"
        case .offline: "xmark.octagon.fill"
        case .rebootNeeded: "arrow.triangle.2.circlepath.circle.fill"
        case .unknown: "questionmark.circle.dashed"
        }
    }

    var title: String {
        switch self {
        case .online: "Online"
        case .offline: "Offline"
        case .rebootNeeded: "Reboot needed"
        case .unknown: "Unknown"
        }
    }

    var colour: Color {
        switch self {
        case .online: .green
        case .offline: .red
        case .rebootNeeded: .orange
        case .unknown: .secondary
        }
    }
}

extension ServerStatus {
    /// The evidence and when it was gathered. A clock time stays true, unlike "2 minutes ago".
    var explanation: String { summary + (also.map { "\n\n\($0.text)" + Self.when($0.date) } ?? "") }
    var summary: String { "\(state.title). \(evidence)" + Self.when(checkedAt) }

    static func when(_ date: Date?, _ verb: String = "Checked") -> String {
        guard let date else { return "" }
        let isToday = Calendar.current.isDateInToday(date)
        return " \(verb) \(isToday ? "at" : "on") \(date.formatted(date: isToday ? .omitted : .abbreviated, time: .standard))."
    }
}

extension KeyExchange {
    /// Marks servers that a quantum computer could one day listen in on.
    static let classicalSymbol = "lock.trianglebadge.exclamationmark"
}

/// How the last login agreed on its secret, and what that means.
struct KeyExchangeLabel: View {
    let exchange: KeyExchange

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch exchange.isPostQuantum {
            case true?: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            case false?: Image(systemName: KeyExchange.classicalSymbol).foregroundStyle(.orange)
            case nil: EmptyView()
            }
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var text: String {
        switch exchange.isPostQuantum {
        case true?: "Post-quantum, with \(exchange.name)"
        case false?: """
            Not post-quantum yet, with \(exchange.name). A quantum computer may one day read what someone records today. \
            OpenSSH 9.0 or later on the server usually fixes this.
            """
        case nil: exchange.name
        }
    }
}

struct StatusBadge: View {
    let status: ServerStatus
    var size: CGFloat = 13
    /// Increased on a selected row, where the accent colour is behind the symbol.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let isSelected = prominence == .increased
        Image(systemName: status.state.symbol)
            // On a selected row macOS turns palette colours white, so use a white shape with the mark cut out.
            .symbolRenderingMode(isSelected ? .monochrome : .palette)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(isSelected || status.state != .unknown ? .white : .secondary, status.state.colour)
            .contentTransition(.symbolEffect(.replace))
            .help(status.explanation)
            .accessibilityLabel(status.state.title)
            .accessibilityHint(status.evidence)
    }
}
