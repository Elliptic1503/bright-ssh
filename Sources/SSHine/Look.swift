import SSHineCore
import SwiftUI

// The few sizes and colours that everything uses. DESIGN.md says what they're for.

enum Space {
    static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 20, xl: CGFloat = 32
    /// Between a symbol and its words, and above and below what's in a thin bar.
    static let gap: CGFloat = 6
}

enum Radius {
    /// Bars and highlights, fields and code, and the field that floats above everything.
    static let small: CGFloat = 5, medium: CGFloat = 8, large: CGFloat = 20
}

enum Height {
    static let tabs: CGFloat = 32, tab: CGFloat = 24, paneHeader: CGFloat = 24, bar: CGFloat = 36
}

nonisolated extension Color {
    /// Needs a person, but not this minute. Always next to a symbol or a word, like `alarm`.
    static let warning = adaptive(light: 0x9E5400, dark: 0xFFA840, strongLight: 0x7A3F00, strongDark: 0xFFC078)
    /// Doesn't work, or may be dangerous.
    static let alarm = adaptive(light: 0xC21717, dark: 0xFF6B66, strongLight: 0x9A0B0B, strongDark: 0xFF9994)
    /// Something somebody asked about is fine, or was added. Servers that are simply healthy stay grey.
    static let good = adaptive(light: 0x1B7030, dark: 0x5BD075, strongLight: 0x0F5220, strongDark: 0x8BE59E)
    /// Captions and other text that comes second. The system's own grey is too pale for small text.
    static let quietText = adaptive(light: 0x5E5E63, dark: 0xB0B0B7, strongLight: 0x36363A, strongDark: 0xD6D6DB)
    /// Only broadcast uses this one.
    static let broadcast = adaptive(light: 0xC2175C, dark: 0xF0578F, strongLight: 0x99104A, strongDark: 0xFF8CB5)
    /// Dark enough for white text in both appearances.
    static let broadcastBar = adaptive(light: 0xAE1455, dark: 0xAE1455, strongLight: 0x8F0F45, strongDark: 0x8F0F45)
    static let terminal = Color(nsColor: .terminal)
    /// Behind the glass of what floats above the window, so that text on it stays readable.
    static let panel = adaptive(light: 0xFFFFFF, dark: 0x2B2B2E).opacity(0.72)

    static func adaptive(light: Int, dark: Int, strongLight: Int? = nil, strongDark: Int? = nil) -> Color {
        Color(nsColor: .adaptive(light: light, dark: dark, strongLight: strongLight, strongDark: strongDark))
    }
}

/// `quietText`, but light on a selected row, where the accent colour is behind it.
struct Quiet: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color { environment.backgroundProminence == .increased ? .white.opacity(0.9) : .quietText }
}

extension ShapeStyle where Self == Quiet { static var quiet: Quiet { Quiet() } }

nonisolated extension NSColor {
    static let terminal = adaptive(light: 0xFCFCFB, dark: 0x13151A)

    /// The last two are for people who've turned on Increase Contrast.
    static func adaptive(light: Int, dark: Int, strongLight: Int? = nil, strongDark: Int? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: hex(dark)
            case .accessibilityHighContrastDarkAqua: hex(strongDark ?? dark)
            case .accessibilityHighContrastAqua: hex(strongLight ?? light)
            default: hex(light)
            }
        }
    }

    static func hex(_ value: Int) -> NSColor {
        NSColor(srgbRed: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255, alpha: 1)
    }
}

// MARK: Status

/// How a server is doing, as one small symbol. Healthy ones stay in the background.
enum Mark: Hashable {
    case online, unknown, concern(Concern.Kind)

    var symbol: String {
        switch self {
        case .online: "circle.fill"
        case .unknown: "circle.dotted"
        case .concern(let kind): kind.symbol
        }
    }

    var colour: Color {
        switch self {
        case .online: .quietText.opacity(0.7)
        case .unknown: .quietText
        case .concern(let kind): kind.colour
        }
    }

    var title: String {
        switch self {
        case .online: "Online"
        case .unknown: "Unknown"
        case .concern(let kind): kind.title
        }
    }
}

/// Takes the same room in every state, so nothing next to it moves when the state changes.
struct MarkView: View {
    let mark: Mark
    var size: CGFloat = 13
    /// Increased on a selected row, where the accent colour is behind the symbol.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Image(systemName: mark.symbol)
            .font(.system(size: mark == .online ? size * 0.5 : size))
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(mark.colour))
            .frame(width: size + 4, height: size + 4)
            .accessibilityLabel(mark.title)
    }
}

extension Concern.Kind {
    /// Each has an outline of its own, so it doesn't depend on colour.
    var symbol: String {
        switch self {
        case .hostKeyChanged: "exclamationmark.shield.fill"
        case .offline: "xmark.octagon.fill"
        case .loginStopped: "person.crop.circle.badge.exclamationmark.fill"
        case .diskNearlyFull: "internaldrive.fill"
        case .rebootNeeded: "arrow.clockwise.circle.fill"
        }
    }

    var colour: Color {
        switch self {
        case .hostKeyChanged, .offline: .alarm
        case .loginStopped, .diskNearlyFull, .rebootNeeded: .warning
        }
    }

    var title: String {
        switch self {
        case .hostKeyChanged: "Host key changed"
        case .offline: "Offline"
        case .loginStopped: "Can't log in"
        case .diskNearlyFull: "Disk nearly full"
        case .rebootNeeded: "Reboot needed"
        }
    }

    /// For the end of a row in the list.
    var short: String {
        switch self {
        case .hostKeyChanged: "Key changed"
        case .offline: "Offline"
        case .loginStopped: "Can't log in"
        case .diskNearlyFull: "Disk full"
        case .rebootNeeded: "Reboot"
        }
    }
}

extension [String] {
    /// Such as "aurora, media and backup".
    var inWords: String { count < 2 ? first ?? "" : dropLast().joined(separator: ", ") + " and " + last! }
}

// MARK: Dates

/// Dates as clock times. They stay true without being updated, unlike "2 minutes ago".
enum When {
    /// Such as "07:12", "yesterday, 22:40", "Tuesday" or "3 December".
    static func text(_ date: Date, now: Date = .now) -> String {
        let calendar = Calendar.current, time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "yesterday, \(time)" }
        if date < now, now.timeIntervalSince(date) < 6 * 86_400 { return date.formatted(.dateTime.weekday(.wide)) }
        return date.formatted(.dateTime.day().month(.wide))
    }

    static func since(_ date: Date) -> String { "since \(text(date))" }

    /// Such as " Checked at 09:41." Empty if there's no date.
    static func sentence(_ date: Date?, _ verb: String = "Checked") -> String {
        guard let date else { return "" }
        let isToday = Calendar.current.isDateInToday(date)
        return " \(verb) \(isToday ? "at \(text(date))" : text(date))."
    }
}

// MARK: Key exchange

extension KeyExchange {
    /// Marks servers that a quantum computer could one day listen in on.
    static let classicalSymbol = "lock.trianglebadge.exclamationmark"
}

// MARK: Small parts

/// A line of a list that does something when it's clicked, and shows it when the pointer is over it.
struct QuietButtonStyle: ButtonStyle {
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
            .background(.quaternary.opacity(configuration.isPressed ? 1 : isHovering ? 0.6 : 0), in: .rect(cornerRadius: Radius.small))
            .contentShape(.rect)
            .onHover { isHovering = $0 }
    }
}

/// Lays things out in lines, as text does.
struct Flow: Layout {
    let spacing: CGFloat, lineSpacing: CGFloat

    private func places(_ width: CGFloat, _ subviews: Subviews) -> (places: [CGPoint], size: CGSize) {
        var places: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += height + lineSpacing; height = 0 }
            places.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            height = max(height, size.height)
            widest = max(widest, x - spacing)
        }
        return (places, CGSize(width: min(widest, width), height: y + height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { places(proposal.width ?? .infinity, subviews).size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, place) in zip(subviews, places(bounds.width, subviews).places) {
            subview.place(at: CGPoint(x: bounds.minX + place.x, y: bounds.minY + place.y), proposal: .unspecified)
        }
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .firstTextBaseline, let first = subviews.first else { return nil }
        return bounds.minY + first.dimensions(in: .unspecified)[.firstTextBaseline]
    }
}

/// A key's fingerprint. Text normally adds a hyphen where a long word goes on in the next line, and here that would
/// look like part of the fingerprint. No language, no hyphens.
struct Fingerprint: View {
    let text: String, font: Font

    init(_ text: String, font: Font = .callout) { (self.text, self.font) = (text, font) }

    var body: some View {
        Text(text).font(font.monospaced()).typesettingLanguage(.init(identifier: "zxx")).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}
