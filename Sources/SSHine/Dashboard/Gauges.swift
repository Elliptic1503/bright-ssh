import SwiftUI

/// A list of values that SwiftUI can animate, for one bar per core.
nonisolated struct AnimatableValues: VectorArithmetic {
    var values: [Double]

    static let zero = AnimatableValues(values: [])
    static func + (left: Self, right: Self) -> Self { combine(left, right, +) }
    static func - (left: Self, right: Self) -> Self { combine(left, right, -) }
    mutating func scale(by factor: Double) { for index in values.indices { values[index] *= factor } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }

    private static func combine(_ left: Self, _ right: Self, _ operation: (Double, Double) -> Double) -> Self {
        // SwiftUI starts from an empty list, and a server can turn cores off and on.
        Self(values: (0..<max(left.values.count, right.values.count)).map { index in
            operation(index < left.values.count ? left.values[index] : 0, index < right.values.count ? right.values[index] : 0)
        })
    }
}

extension Double {
    /// To a whole per cent. Every movement of a gauge redraws the window for as long as it lasts,
    /// so changes too small to see shouldn't start one.
    nonisolated var wholePercent: Double { (self * 100).rounded() / 100 }
}

extension Animation {
    /// Well within the time between two samples.
    static let gauge = Animation.smooth(duration: 0.6)
}

/// CPU use as a sun, whose rays light up one after the other.
struct SunGauge: View {
    let value: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// From here on it's worth a look.
    static let limit = 0.9

    init(value: Double) { self.value = value.wholePercent }

    var body: some View {
        let colour = value >= Self.limit ? Color.warning : .primary, top = Angle.degrees(-90)
        ZStack {
            SunRays(value: 0, isTrack: true).fill(.primary.opacity(0.14))
            SunRays(value: value).fill(AngularGradient(colors: [colour.opacity(0.45), colour], center: .center, startAngle: top, endAngle: top + .degrees(max(6, 360 * value))))
        }
        .animation(reduceMotion ? nil : .gauge, value: value)
        .overlay { GaugeText(value: value.formatted(.percent.precision(.fractionLength(0))), title: "CPU") }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel("CPU")
        .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
    }
}

private struct GaugeText: View {
    let value: String, title: String

    var body: some View {
        VStack(spacing: 0) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(title).font(.callout)
        }
        .foregroundStyle(.primary).lineLimit(1).fixedSize()
    }
}

private nonisolated struct SunRays: Shape {
    var value: Double
    /// The short rays that are always there.
    var isTrack = false
    var animatableData: Double {
        get { value }
        set { value = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) / 2, count = 60, width = max(1, radius * 0.045)
        var path = Path()
        for index in 0..<count {
            let lit = isTrack ? 0 : min(1, max(0, value * Double(count) - Double(index)))
            guard isTrack || lit > 0 else { break }
            // Not quite even, as light is.
            let glow = 0.13 + 0.05 * sin(Double(index) * 0.9) + 0.03 * sin(Double(index) * 2.3), length = radius * (0.1 + lit * glow)
            let ray = Path(roundedRect: CGRect(x: -width / 2, y: -radius * 0.7 - length, width: width, height: length), cornerRadius: width / 2)
            path.addPath(ray, transform: CGAffineTransform(translationX: rect.midX, y: rect.midY).rotated(by: 2 * .pi * (Double(index) + 0.5) / Double(count)))
        }
        return path
    }
}

/// Memory as water in a glass, with a gentle swell.
struct WaterGauge: View {
    let level: Double
    let amount: String
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(level: Double, amount: String) {
        self.level = level.wholePercent
        self.amount = amount
    }

    var body: some View {
        let isStill = reduceMotion || !model.isVisible
        ZStack {
            Circle().fill(.primary.opacity(0.06))
            GeometryReader { geometry in
                let size = geometry.size, wavelength = size.width / 1.3
                // Two waves at different speeds never look like a loop. They're pale enough for text on top.
                ForEach([(seconds: 5.7, start: 0.0, opacity: 0.22), (seconds: 3.7, start: 0.34, opacity: 0.32)], id: \.seconds) { wave in
                    Drifting(motion: isStill ? .still : .looping(by: wavelength, duration: wave.seconds)) {
                        Wave(wavelength: wavelength, height: isStill ? 0 : 2.5, start: wave.start).fill(Color.accentColor.opacity(wave.opacity))
                    }
                    .frame(width: size.width + wavelength, height: size.height)
                    .offset(y: size.height * (1 - min(1, max(0, level))) - 2.5)
                }
            }
            .clipShape(.circle)
        }
        .animation(reduceMotion ? nil : .gauge, value: level)
        .overlay { GaugeText(value: amount, title: "Memory") }
        .aspectRatio(1, contentMode: .fit)
        // As big as the sun without its longest rays.
        .padding(Space.s)
        .accessibilityElement()
        .accessibilityLabel("Memory")
        .accessibilityValue("\(amount), \(level.formatted(.percent.precision(.fractionLength(0))))")
    }
}

/// Water with a rippled surface. The ripple starts at the top edge.
private nonisolated struct Wave: Shape {
    let wavelength: CGFloat
    let height: CGFloat
    /// 0 to 1, as a part of the wavelength.
    let start: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY + 5))
        for x in stride(from: rect.minX, through: rect.maxX + 3, by: 3) {
            path.addLine(to: CGPoint(x: x, y: rect.minY + 2.5 + height * sin((x / wavelength + start) * 2 * .pi)))
        }
        path.addLine(to: CGPoint(x: rect.maxX + 3, y: rect.maxY + 5))
        return path
    }
}

/// One bar per core, with its number on hover.
struct CoreBars: View {
    let cores: [Double]
    @State private var hovered: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(cores: [Double]) { self.cores = cores.map(\.wholePercent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(cores.count == 1 ? "1 core" : "\(cores.count) cores")
                Spacer()
                if let hovered, cores.indices.contains(hovered) { Text("Core \(hovered): \(cores[hovered].formatted(.percent.precision(.fractionLength(0))))") }
            }
            .font(.callout).foregroundStyle(.quiet)
            ZStack(alignment: .bottomLeading) {
                CoreColumns(values: .init(values: cores.map { _ in 1 })).fill(.primary.opacity(0.08))
                CoreColumns(values: .init(values: cores)).fill(.primary.opacity(0.7))
            }
            .animation(reduceMotion ? nil : .gauge, value: cores)
            .frame(height: 18)
            .overlay {
                GeometryReader { geometry in
                    PointerReader { point in
                        let index = point.map { Int($0.x / CoreColumns.pitch(cores.count, in: geometry.size.width)) }
                        if index != hovered { hovered = index }
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Load per core")
        .accessibilityValue(cores.enumerated().map { "Core \($0): \(Int(($1 * 100).rounded())) per cent" }.joined(separator: ", "))
    }
}

private nonisolated struct CoreColumns: Shape {
    var values: AnimatableValues
    var animatableData: AnimatableValues {
        get { values }
        set { values = newValue }
    }

    static func pitch(_ count: Int, in width: CGFloat) -> CGFloat { count == 0 ? width : width / CGFloat(count) }

    func path(in rect: CGRect) -> Path {
        let pitch = Self.pitch(values.values.count, in: rect.width), width = max(0.5, pitch - (pitch > 6 ? 2 : pitch * 0.25))
        var path = Path()
        for (index, value) in values.values.enumerated() {
            let height = max(1, rect.height * min(1, max(0, value))), radius = min(2, width / 2, height)
            path.addRoundedRect(in: CGRect(x: rect.minX + CGFloat(index) * pitch, y: rect.maxY - height, width: width, height: height),
                                cornerRadii: .init(topLeading: radius, topTrailing: radius))
        }
        return path
    }
}

/// A thin bar with a pale track.
struct UsageBar: View {
    let fraction: Double
    let colour: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(.primary.opacity(0.1))
                Rectangle().fill(colour).frame(width: geometry.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: 5)
        .clipShape(.rect(cornerRadius: 2.5))
        .animation(reduceMotion ? nil : .gauge, value: fraction.wholePercent)
        .accessibilityHidden(true)
    }
}
