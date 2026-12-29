import SSHineCore
import Charts
import SwiftUI

/// The last few minutes, flowing from right to left. Hovering shows the numbers at one moment.
struct HistoryChart: View {
    struct Series: Identifiable {
        let name: String
        let colour: Color
        /// Below the line, for traffic in the other direction.
        var isMirrored = false
        let value: (StatsFrame) -> Double
        var id: String { name }
    }

    let samples: [LiveStats.Sample]
    let series: [Series]
    /// The top of the scale. A mirrored chart uses it both ways.
    let top: Double
    let format: (Double) -> String
    var height: CGFloat = 110
    @State private var hover: CGPoint?

    private var bottom: Double { series.contains(where: \.isMirrored) ? -top : 0 }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    grid
                    FlowingMarks(samples: samples, series: series, scale: bottom...top, width: geometry.size.width)
                    if let hover, let sample = sample(at: hover.x, width: geometry.size.width) { details(sample, geometry.size) }
                }
                .contentShape(.rect)
                .onContinuousHover { phase in if case .active(let point) = phase { hover = point } else { hover = nil } }
            }
            .frame(height: height)
            .clipShape(.rect(cornerRadius: 4))
            HStack {
                Text("\(Int(LiveStats.window / 60)) minutes ago")
                Spacer()
                Text("now")
            }
            .font(.caption2).foregroundStyle(.tertiary)
        }
        .accessibilityElement()
        .accessibilityLabel(series.map(\.name).joined(separator: " and ") + " over the last few minutes")
        .accessibilityValue(samples.last.map { last in series.map { "\($0.name) \(format($0.value(last.frame)))" }.joined(separator: ", ") } ?? "No data yet")
    }

    private var grid: some View {
        let lines = bottom < 0 ? [top, 0, bottom] : [top, top / 2, 0]
        return GeometryReader { geometry in
            ForEach(Array(lines.enumerated()), id: \.offset) { index, value in
                let y = geometry.size.height * (top - value) / (top - bottom)
                Rectangle().fill(.separator).frame(height: 1).offset(y: min(y, geometry.size.height - 1))
                if index != 1 || bottom == 0, value != 0 {
                    Text(format(abs(value))).font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                        .offset(y: value < 0 ? geometry.size.height - 16 : y + 2)
                }
            }
        }
    }

    private func sample(at x: CGFloat, width: CGFloat) -> LiveStats.Sample? {
        guard let end = samples.last?.frame.date, width > 0 else { return nil }
        let date = end.addingTimeInterval(-LiveStats.window * (1 - x / width))
        guard let nearest = samples.min(by: { abs($0.frame.date.timeIntervalSince(date)) < abs($1.frame.date.timeIntervalSince(date)) }),
              abs(nearest.frame.date.timeIntervalSince(date)) < 6 else { return nil }
        return nearest
    }

    @ViewBuilder private func details(_ sample: LiveStats.Sample, _ size: CGSize) -> some View {
        let end = samples.last?.frame.date ?? .now
        let x = size.width * (1 - end.timeIntervalSince(sample.frame.date) / LiveStats.window)
        Rectangle().fill(.secondary).frame(width: 1).offset(x: x).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
            Text(sample.frame.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)
            ForEach(series) { series in
                HStack(spacing: 4) {
                    Circle().fill(series.colour).frame(width: 7, height: 7)
                    Text(series.name)
                    Text(format(series.value(sample.frame))).fontWeight(.semibold)
                }
            }
        }
        .font(.caption).monospacedDigit().fixedSize()
        .padding(6)
        .background(.regularMaterial, in: .rect(cornerRadius: 6))
        .alignmentGuide(.leading) { x > size.width / 2 ? $0.width - x + 8 : -x - 8 }
        .padding(.top, 4)
        .allowsHitTesting(false)
    }
}

/// The chart is drawn once per sample and then only slides, which costs far less than drawing it for every frame.
private struct FlowingMarks: View {
    let samples: [LiveStats.Sample]
    let series: [HistoryChart.Series]
    let scale: ClosedRange<Double>
    let width: CGFloat
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let end = samples.last?.frame.date ?? .now
        let previous = samples.dropLast().last?.frame.date ?? end
        // How far the new sample pushed everything to the left.
        let step = min(10, max(0, end.timeIntervalSince(previous))) / LiveStats.window * width
        let isStill = reduceMotion || !model.isVisible
        chart(until: end).keyframeAnimator(initialValue: 0.0, trigger: isStill ? .distantPast : end) { content, shift in
            content.offset(x: shift)
        } keyframes: { _ in
            MoveKeyframe(isStill ? 0 : step)
            LinearKeyframe(0, duration: LiveStats.interval)
        }
    }

    private func chart(until end: Date) -> some View {
        Chart {
            ForEach(series) { series in
                ForEach(samples) { sample in
                    let value = series.value(sample.frame) * (series.isMirrored ? -1 : 1), line = "\(series.name) \(sample.run)"
                    AreaMark(x: .value("Time", sample.frame.date), y: .value(series.name, value), series: .value("Line", line), stacking: .unstacked)
                        .foregroundStyle(series.colour.opacity(0.14))
                    LineMark(x: .value("Time", sample.frame.date), y: .value(series.name, value), series: .value("Line", line))
                        .foregroundStyle(series.colour)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .interpolationMethod(.monotone)
        }
        .chartXScale(domain: end.addingTimeInterval(-LiveStats.window)...end)
        .chartYScale(domain: scale)
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
        .accessibilityHidden(true)
    }
}
