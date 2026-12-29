import SwiftUI

/// One colour for each thing that's measured, the same everywhere. Checked for contrast and colour blindness
/// in light and dark. Text never uses them.
enum StatsColour {
    static let cpu = adaptive(light: 0xF47230, dark: 0xE76624)
    static let memory = adaptive(light: 0x257DE0, dark: 0x338CED)
    static let download = adaptive(light: 0x00B894, dark: 0x00A888)
    static let upload = adaptive(light: 0x6A4CE2, dark: 0x9887EF)
    static let sunlight = adaptive(light: 0xFBB315, dark: 0xF2A600)

    private static func adaptive(light: Int, dark: Int) -> Color {
        func colour(_ hex: Int) -> NSColor {
            NSColor(srgbRed: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? colour(dark) : colour(light) })
    }
}

/// A list of values that SwiftUI can animate, for one bar or ray per core.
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

/// CPU use as a sun. Its rays are the cores, and grow with their load.
struct SunGauge: View {
    let cpu: Double
    let cores: [Double]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(cpu: Double, cores: [Double]) {
        self.cpu = cpu.wholePercent
        self.cores = cores.map(\.wholePercent)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height), disc = size * 0.5
            ZStack {
                Circle().fill(StatsColour.sunlight).frame(width: disc, height: disc)
                    .blur(radius: size * 0.09).opacity(0.15 + 0.6 * cpu).scaleEffect(1 + 0.35 * cpu)
                SunRays(values: .init(values: cores.map { _ in 1 })).fill(StatsColour.cpu.opacity(0.16))
                SunRays(values: .init(values: cores)).fill(StatsColour.cpu)
                Circle().fill(LinearGradient(colors: [StatsColour.sunlight, StatsColour.cpu], startPoint: .top, endPoint: .bottom))
                    .frame(width: disc, height: disc)
                // Always dark, because the sun is bright in both modes.
                if size > 100 {
                    VStack(spacing: -2) {
                        Text(cpu, format: .percent.precision(.fractionLength(0))).font(.system(size: size * 0.17, weight: .semibold))
                            .contentTransition(.numericText(value: cpu))
                        Text("CPU").font(.system(size: size * 0.06, weight: .medium)).opacity(0.75)
                    }
                    .foregroundStyle(Color(white: 0.1))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .animation(reduceMotion ? nil : .gauge, value: cores)
        .accessibilityElement()
        .accessibilityLabel("CPU")
        .accessibilityValue(Text("\(cpu, format: .percent.precision(.fractionLength(0))) of \(cores.count) cores"))
    }
}

private nonisolated struct SunRays: Shape {
    var values: AnimatableValues
    var animatableData: AnimatableValues {
        get { values }
        set { values = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard !values.values.isEmpty else { return Path() }
        let size = min(rect.width, rect.height), inner = size * 0.285, outer = size * 0.5
        // With only a few cores each one gets several rays side by side. A sun with two rays looks broken.
        let each = max(1, Int((16.0 / Double(values.values.count)).rounded(.up))), count = values.values.count * each
        let width = max(1, min(size * 0.045, 2 * .pi * inner / Double(count) * 0.62))
        var path = Path()
        for index in 0..<count {
            let value = min(1, max(0, values.values[index / each]))
            // Rays always show a little, so an idle core is still a core.
            let length = (outer - inner) * (0.12 + 0.88 * value)
            let ray = Path(roundedRect: CGRect(x: -width / 2, y: -inner - length, width: width, height: length), cornerRadius: width / 2)
            path.addPath(ray, transform: CGAffineTransform(translationX: rect.midX, y: rect.midY).rotated(by: 2 * .pi * (Double(index) + 0.5) / Double(count)))
        }
        return path
    }
}

/// Memory as water in a glass, with a gentle swell.
struct WaterGauge: View {
    let level: Double
    let caption: String
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(level: Double, caption: String) {
        self.level = level.wholePercent
        self.caption = caption
    }

    var body: some View {
        let isStill = reduceMotion || !model.isVisible
        ZStack {
            Circle().fill(StatsColour.memory.opacity(0.08))
            GeometryReader { geometry in
                let size = geometry.size, wavelength = size.width / 1.3
                // Two waves at different speeds never look like a loop.
                ForEach([(seconds: 5.7, start: 0.0, opacity: 0.28), (seconds: 3.7, start: 0.34, opacity: 0.42)], id: \.seconds) { wave in
                    Drifting(motion: isStill ? .still : .looping(by: wavelength, duration: wave.seconds)) {
                        Wave(wavelength: wavelength, height: isStill ? 0 : 2.5, start: wave.start).fill(StatsColour.memory.opacity(wave.opacity))
                    }
                    .frame(width: size.width + wavelength, height: size.height)
                    .offset(y: size.height * (1 - min(1, max(0, level))) - 2.5)
                }
            }
            .clipShape(.circle)
            Circle().strokeBorder(StatsColour.memory.opacity(0.55), lineWidth: 1.5)
        }
        .animation(reduceMotion ? nil : .gauge, value: level)
        .overlay {
            VStack(spacing: 0) {
                Text(level, format: .percent.precision(.fractionLength(0))).font(.system(size: 26, weight: .semibold)).contentTransition(.numericText(value: level))
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Memory")
        .accessibilityValue(Text("\(level, format: .percent.precision(.fractionLength(0))), \(caption)"))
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
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                ZStack(alignment: .bottomLeading) {
                    CoreColumns(values: .init(values: cores.map { _ in 1 })).fill(StatsColour.cpu.opacity(0.14))
                    CoreColumns(values: .init(values: cores)).fill(StatsColour.cpu)
                }
                .animation(reduceMotion ? nil : .gauge, value: cores)
                .contentShape(.rect)
                .onContinuousHover { phase in
                    guard case .active(let point) = phase else { hovered = nil; return }
                    let index = Int(point.x / CoreColumns.pitch(cores.count, in: geometry.size.width))
                    hovered = cores.indices.contains(index) ? index : nil
                }
            }
            .frame(height: 44)
            Text(hovered.flatMap { cores.indices.contains($0) ? "Core \($0): \(cores[$0].formatted(.percent.precision(.fractionLength(0))))" : nil }
                ?? "\(cores.count) core\(cores.count == 1 ? "" : "s")")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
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

    static func pitch(_ count: Int, in width: CGFloat) -> CGFloat { count == 0 ? width : min(26, width / CGFloat(count)) }

    func path(in rect: CGRect) -> Path {
        let pitch = Self.pitch(values.values.count, in: rect.width), width = max(0.5, pitch - (pitch > 5 ? 2 : pitch * 0.25))
        var path = Path()
        for (index, value) in values.values.enumerated() {
            let height = max(1.5, rect.height * min(1, max(0, value))), radius = min(4, width / 2, height)
            path.addRoundedRect(in: CGRect(x: rect.minX + CGFloat(index) * pitch, y: rect.maxY - height, width: width, height: height),
                                cornerRadii: .init(topLeading: radius, topTrailing: radius))
        }
        return path
    }
}

/// A thin bar with a lighter track of the same colour.
struct UsageBar: View {
    let fraction: Double
    let colour: Color
    var height: CGFloat = 8
    /// 0 to 1, for a limit such as the number of cores.
    var mark: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(colour.opacity(0.18))
                Capsule().fill(colour).frame(width: max(height, geometry.size.width * min(1, max(0, fraction)))).opacity(fraction > 0 ? 1 : 0)
                if let mark {
                    Rectangle().fill(.secondary).frame(width: 1.5, height: height + 6).offset(x: geometry.size.width * mark - 0.75)
                }
            }
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .gauge, value: fraction.wholePercent)
        .accessibilityHidden(true)
    }
}
