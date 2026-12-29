import BrightCore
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
    var explanation: String {
        var text = "\(state.title). \(evidence)"
        if let checkedAt {
            let isToday = Calendar.current.isDateInToday(checkedAt)
            text += " Checked \(isToday ? "at" : "on") \(checkedAt.formatted(date: isToday ? .omitted : .abbreviated, time: .standard))."
        }
        return text
    }
}

struct StatusBadge: View {
    let status: ServerStatus
    var size: CGFloat = 13

    var body: some View {
        Image(systemName: status.state.symbol)
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(status.state.colour)
            .contentTransition(.symbolEffect(.replace))
            .help(status.explanation)
            .accessibilityLabel(status.state.title)
            .accessibilityHint(status.evidence)
    }
}
