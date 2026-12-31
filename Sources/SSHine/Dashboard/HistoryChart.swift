import SSHineCore
import Charts
import SwiftUI

/// The last few minutes, flowing from right to left. The number for now is in the title, and changes to
/// the one under the pointer. All charts next to each other show the same moment.
struct HistoryChart: View {
    struct Line: Identifiable {
        let name: String
        let colour: Color
        /// Below the middle, for traffic in the other direction.
        var isMirrored = false
        let value: (StatsFrame) -> Double
        var id: String { name }
    }

    let title: String
    let samples: [LiveStats.Sample]
    let lines: [Line]
    /// The top of the scale. A mirrored chart uses it both ways.
    let top: Double
    /// What the top stands for, if that isn't obvious.
    var scale: String?
    @Binding var moment: Date?
    let format: (StatsFrame) -> String

    private var isMirrored: Bool { lines.contains(where: \.isMirrored) }

    var body: some View {
        let sample = moment.flatMap(nearest)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                Spacer(minLength: Space.s)
                Text((sample ?? samples.last).map { ($0 == sample ? $0.frame.date.formatted(date: .omitted, time: .standard) + "  " : "") + format($0.frame) } ?? "")
                    .foregroundStyle(sample == nil ? Color.quietText : .primary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.callout).monospacedDigit()
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    ForEach(isMirrored ? [0, 0.5, 1] : [0.0, 1], id: \.self) { place in
                        Rectangle().fill(.separator).frame(height: 1).offset(y: min(geometry.size.height * place, geometry.size.height - 1))
                    }
                    FlowingMarks(samples: samples, lines: lines, scale: (isMirrored ? -top : 0)...top, width: geometry.size.width)
                    if let sample, let end = samples.last?.frame.date {
                        Rectangle().fill(.primary).frame(width: 1).offset(x: geometry.size.width * (1 - end.timeIntervalSince(sample.frame.date) / LiveStats.window))
                    }
                    labels
                    PointerReader { point in
                        moment = point.flatMap { point in samples.last?.frame.date.addingTimeInterval(-LiveStats.window * (1 - point.x / max(1, geometry.size.width))) }
                    }
                }
            }
            .frame(height: isMirrored ? 56 : 42)
            .clipShape(.rect)
        }
        .accessibilityElement()
        .accessibilityLabel("\(title), last few minutes")
        .accessibilityValue(samples.last.map { format($0.frame) } ?? "No data yet")
    }

    /// Which half is which, and how much the edge is.
    @ViewBuilder private var labels: some View {
        if isMirrored {
            VStack(alignment: .leading) {
                HStack { Text(lines.first?.name ?? ""); Spacer(); if let scale { Text(scale) } }
                Spacer(minLength: 0)
                Text(lines.last?.name ?? "")
            }
            .font(.caption).foregroundStyle(.quiet).padding(.vertical, 1)
        }
    }

    private func nearest(_ date: Date) -> LiveStats.Sample? {
        guard let sample = samples.min(by: { abs($0.frame.date.timeIntervalSince(date)) < abs($1.frame.date.timeIntervalSince(date)) }),
              abs(sample.frame.date.timeIntervalSince(date)) < 6 else { return nil }
        return sample
    }
}

/// The chart is drawn once per sample and then only slides, which costs far less than drawing it for every frame.
private struct FlowingMarks: View {
    let samples: [LiveStats.Sample]
    let lines: [HistoryChart.Line]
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
        Drifting(motion: isStill ? .still : .arriving(from: step, duration: LiveStats.interval, id: end)) { chart(until: end) }
    }

    private func chart(until end: Date) -> some View {
        Chart {
            ForEach(lines) { line in
                ForEach(samples) { sample in
                    let value = line.value(sample.frame) * (line.isMirrored ? -1 : 1), run = "\(line.name) \(sample.run)"
                    AreaMark(x: .value("Time", sample.frame.date), y: .value(line.name, value), series: .value("Line", run), stacking: .unstacked)
                        .foregroundStyle(line.colour.opacity(0.13))
                    LineMark(x: .value("Time", sample.frame.date), y: .value(line.name, value), series: .value("Line", run))
                        .foregroundStyle(line.colour)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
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
