import CoreGraphics
import Foundation

/// How a tab is divided into panes.
public indirect enum PaneTree: Hashable, Codable, Sendable {
    public enum Axis: String, Codable, Sendable { case sideBySide, stacked }
    public enum Direction: Sendable { case left, right, up, down }

    case pane(UUID)
    case split(id: UUID, axis: Axis, fraction: Double, first: PaneTree, second: PaneTree)

    public var panes: [UUID] {
        switch self {
        case .pane(let id): [id]
        case .split(_, _, _, let first, let second): first.panes + second.panes
        }
    }

    /// Puts a new pane to the right of, or below, an existing one.
    public func splitting(_ pane: UUID, _ axis: Axis, adding new: UUID) -> PaneTree {
        switch self {
        case .pane(pane): .split(id: UUID(), axis: axis, fraction: 0.5, first: self, second: .pane(new))
        case .pane: self
        case .split(let id, let own, let fraction, let first, let second):
            .split(id: id, axis: own, fraction: fraction, first: first.splitting(pane, axis, adding: new), second: second.splitting(pane, axis, adding: new))
        }
    }

    /// The space goes to the neighbour. Nil if nothing is left.
    public func removing(_ pane: UUID) -> PaneTree? {
        switch self {
        case .pane(let id): return id == pane ? nil : self
        case .split(let id, let axis, let fraction, let first, let second):
            guard let first = first.removing(pane) else { return second }
            guard let second = second.removing(pane) else { return first }
            return .split(id: id, axis: axis, fraction: fraction, first: first, second: second)
        }
    }

    public func setting(fraction new: Double, of split: UUID) -> PaneTree {
        guard case .split(let id, let axis, let fraction, let first, let second) = self else { return self }
        return .split(id: id, axis: axis, fraction: id == split ? min(0.9, max(0.1, new)) : fraction,
                      first: first.setting(fraction: new, of: split), second: second.setting(fraction: new, of: split))
    }

    /// A saved fraction could be anything, even "not a number".
    var withUsableFractions: PaneTree {
        guard case .split(let id, let axis, let fraction, let first, let second) = self else { return self }
        return .split(id: id, axis: axis, fraction: fraction.isFinite ? min(0.9, max(0.1, fraction)) : 0.5,
                      first: first.withUsableFractions, second: second.withUsableFractions)
    }

    public struct Divider: Hashable, Sendable, Identifiable {
        public let id: UUID
        public let axis: Axis
        public let frame: CGRect
        /// The area the split covers, for turning a drag into a fraction.
        public let area: CGRect
    }

    public func layout(in area: CGRect, spacing: CGFloat) -> (panes: [UUID: CGRect], dividers: [Divider]) {
        switch self {
        case .pane(let id): return ([id: area], [])
        case .split(let id, let axis, let fraction, let first, let second):
            let sideBySide = axis == .sideBySide
            let length = max(0, (sideBySide ? area.width : area.height) - spacing), start = (length * fraction).rounded()
            let (one, rest) = area.divided(atDistance: start, from: sideBySide ? .minXEdge : .minYEdge)
            let (gap, two) = rest.divided(atDistance: spacing, from: sideBySide ? .minXEdge : .minYEdge)
            let a = first.layout(in: one, spacing: spacing), b = second.layout(in: two, spacing: spacing)
            return (a.panes.merging(b.panes) { $1 }, [Divider(id: id, axis: axis, frame: gap, area: area)] + a.dividers + b.dividers)
        }
    }

    /// The nearest pane in a direction, preferring the one most in line with this one.
    public func neighbour(of pane: UUID, _ direction: Direction) -> UUID? {
        let frames = layout(in: CGRect(x: 0, y: 0, width: 1000, height: 1000), spacing: 0).panes
        guard let own = frames[pane] else { return nil }
        func gap(_ other: CGRect) -> CGFloat {
            switch direction {
            case .left: own.minX - other.maxX
            case .right: other.minX - own.maxX
            case .up: own.minY - other.maxY
            case .down: other.minY - own.maxY
            }
        }
        func overlap(_ other: CGRect) -> CGFloat {
            switch direction {
            case .left, .right: min(own.maxY, other.maxY) - max(own.minY, other.minY)
            case .up, .down: min(own.maxX, other.maxX) - max(own.minX, other.minX)
            }
        }
        return panes.filter { $0 != pane }.compactMap { id in frames[id].map { (id, $0) } }
            .filter { gap($0.1) >= -1 && overlap($0.1) > 1 }
            .min { (gap($0.1), -overlap($0.1)) < (gap($1.1), -overlap($1.1)) }?.0
    }
}
