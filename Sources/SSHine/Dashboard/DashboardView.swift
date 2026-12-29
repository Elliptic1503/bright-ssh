import SSHineCore
import SwiftUI

/// One server's live numbers, full size.
struct DashboardView: View {
    @Environment(AppModel.self) private var model
    let stats: LiveStats
    let serverID: Server.ID?

    var body: some View {
        Group {
            switch stats.phase {
            case .unsupported(let system):
                ContentUnavailableView {
                    Label("No Dashboard for \(system)", systemImage: "gauge.with.dots.needle.0percent")
                } description: {
                    Text("\(stats.name) runs \(system). The dashboard reads what Linux keeps in /proc, so for now it only works there. Terminals work as usual.")
                } actions: { terminalButton }
            case .stopped(let problem):
                VStack(alignment: .leading, spacing: 16) {
                    Text("Can't Open the Dashboard").font(.title2.bold())
                    LoginProblemView(problem: problem, server: model.server(serverID)) { stats.retry() }
                }
                .padding(24).frame(maxWidth: 520).frame(maxHeight: .infinity)
            case _ where stats.latest == nil: waiting
            default: if let frame = stats.latest { dashboard(frame) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var waiting: some View {
        if case .waiting(let problem, _) = stats.phase {
            ContentUnavailableView {
                Label("Not Connected", systemImage: "bolt.horizontal.circle")
            } description: { Text(problem.explanation + " Trying again soon.") } actions: { Button("Try Now") { stats.retry() } }
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text("Logging in to \(stats.name)…").foregroundStyle(.secondary)
            }
        }
    }

    private var terminalButton: some View {
        Button("Open Terminal", systemImage: "terminal") { if let server = model.server(serverID) { model.connect(to: server) } }
            .disabled(model.server(serverID) == nil)
    }

    private func dashboard(_ frame: StatsFrame) -> some View {
        GeometryReader { geometry in
            let isWide = geometry.size.width > 640
            let row = isWide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) : AnyLayout(VStackLayout(spacing: 16))
            ScrollView {
                VStack(spacing: 16) {
                    header(frame)
                    if case .waiting(let problem, _) = stats.phase { lost(problem) }
                    row {
                        SunGauge(cpu: frame.cpu, cores: frame.cores).frame(width: 236, height: 236).padding(.vertical, 4)
                        Card("CPU", symbol: "cpu") {
                            HistoryChart(samples: stats.samples, series: [.init(name: "CPU", colour: StatsColour.cpu, value: \.cpu)], top: 1, format: Self.percent)
                            CoreBars(cores: frame.cores)
                        }
                    }
                    row {
                        VStack(spacing: 14) {
                            WaterGauge(level: frame.memory.fraction, caption: "of \(Self.bytes(frame.memory.total))").frame(width: 140, height: 140)
                            swap(frame.swap)
                        }
                        .frame(width: 236).padding(.vertical, 8)
                        Card("Memory", symbol: "memorychip") {
                            Text("\(Self.bytes(frame.memory.used)) in use, not counting what Linux only borrows for its cache").font(.callout).foregroundStyle(.secondary)
                            HistoryChart(samples: stats.samples, series: [.init(name: "Memory", colour: StatsColour.memory, value: \.memory.fraction)], top: 1, format: Self.percent, height: 96)
                        }
                    }
                    row {
                        Card("Load", symbol: "scalemass") { load(frame) }.frame(maxWidth: isWide ? 236 : .infinity)
                        Card("Network", symbol: "network") { network(frame) }
                    }
                    if !frame.disks.isEmpty { Card("Disks", symbol: "internaldrive") { disks(frame.disks, isWide: isWide) } }
                }
                .padding(20)
                .frame(maxWidth: 980)
                .frame(maxWidth: .infinity)
            }
        }
        .opacity(stats.phase == .live ? 1 : 0.75)
        .background(alignment: .top) {
            // A busy server warms the page a little.
            LinearGradient(colors: [StatsColour.sunlight.opacity(0.05 + 0.2 * frame.cpu), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 260).ignoresSafeArea()
        }
    }

    private func header(_ frame: StatsFrame) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(stats.name).font(.largeTitle.bold()).lineLimit(1).layoutPriority(1)
                    Text(Self.mood(frame.cpu)).font(.title3).foregroundStyle(.secondary).lineLimit(1).contentTransition(.opacity)
                }
                Text([stats.system?.name, stats.system.map { "\($0.kernel) \($0.machine)" }, "up \(Self.duration(frame.uptime))"].compactMap { $0 }.joined(separator: "  ·  "))
                    .foregroundStyle(.secondary).textSelection(.enabled)
                if let system = stats.system { RebootLabel(need: system.reboot).font(.callout) }
            }
            Spacer()
            terminalButton
        }
    }

    private func lost(_ problem: LoginProblem) -> some View {
        HStack {
            Label("These numbers have stopped. \(problem.explanation)", systemImage: "bolt.horizontal.circle").lineLimit(3)
            Spacer()
            Button("Try Now") { stats.retry() }
        }
        .padding(10).background(.orange.opacity(0.15), in: .rect(cornerRadius: 10))
    }

    @ViewBuilder private func swap(_ swap: StatsFrame.Usage) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if swap.total > 0 {
                UsageBar(fraction: swap.fraction, colour: StatsColour.memory)
                Text("Swap: \(Self.bytes(swap.used)) of \(Self.bytes(swap.total))")
            } else {
                Text("No swap").frame(maxWidth: .infinity)
            }
        }
        .font(.caption).foregroundStyle(.secondary).monospacedDigit().padding(.horizontal, 20)
        .accessibilityElement(children: .combine)
    }

    /// Bars reach past the mark when more is waiting than there are cores to do it.
    private func load(_ frame: StatsFrame) -> some View {
        let cores = Double(max(1, frame.cores.count)), scale = max(cores * 1.25, frame.load.max() ?? 0)
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(zip([1, 5, 15], frame.load)), id: \.0) { minutes, value in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("\(minutes) min").foregroundStyle(.secondary)
                        Spacer()
                        Text(value, format: .number.precision(.fractionLength(2))).fontWeight(.medium)
                    }
                    UsageBar(fraction: value / scale, colour: StatsColour.cpu, mark: cores / scale)
                }
                .accessibilityElement(children: .combine)
            }
            Text(frame.cores.count == 1 ? "At the line, the core is always busy." : "At the line, all \(frame.cores.count) cores are busy.").font(.caption).foregroundStyle(.secondary)
        }
        .monospacedDigit()
    }

    private func network(_ frame: StatsFrame) -> some View {
        let peak = stats.samples.lazy.map { max($0.frame.download, $0.frame.upload) }.max() ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                rate("Download", frame.download, "arrow.down", StatsColour.download)
                rate("Upload", frame.upload, "arrow.up", StatsColour.upload)
            }
            HistoryChart(samples: stats.samples, series: [
                .init(name: "Download", colour: StatsColour.download, value: \.download),
                .init(name: "Upload", colour: StatsColour.upload, isMirrored: true, value: \.upload),
            ], top: Self.scale(peak), format: Self.rate, height: 116)
        }
    }

    private func rate(_ name: String, _ value: Double, _ symbol: String, _ colour: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.caption.bold()).foregroundStyle(.white).padding(4).background(colour, in: .circle)
            Text(name).foregroundStyle(.secondary)
            Text(Self.rate(value)).fontWeight(.medium).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func disks(_ disks: [StatsFrame.Disk], isWide: Bool) -> some View {
        // The fullest ones matter most if there are too many to show.
        let shown = disks.count <= 8 ? disks : Array(disks.sorted { $0.space.fraction > $1.space.fraction }.prefix(8))
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(shown) { disk in
                let isNearlyFull = disk.space.fraction >= 0.9
                HStack(spacing: 12) {
                    Text(disk.mount).lineLimit(1).truncationMode(.middle).frame(width: isWide ? 150 : 100, alignment: .leading).help(disk.mount)
                    UsageBar(fraction: disk.space.fraction, colour: isNearlyFull ? .red : .secondary)
                    HStack(spacing: 4) {
                        if isNearlyFull { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel("Nearly full") }
                        Text(Self.percent(disk.space.fraction)).fontWeight(.medium)
                    }
                    .frame(width: 58, alignment: .trailing)
                    if isWide {
                        Text("\(Self.bytes(disk.space.total - disk.space.used)) free").foregroundStyle(.secondary).frame(width: 100, alignment: .trailing)
                    }
                }
                .monospacedDigit()
                .accessibilityElement(children: .combine)
            }
            if disks.count > shown.count { Text("The \(shown.count) fullest of \(disks.count).").font(.caption).foregroundStyle(.secondary) }
        }
    }

    // MARK: Wording

    static func mood(_ cpu: Double) -> String {
        switch cpu {
        case ..<0.03: "is dozing"
        case ..<0.25: "is taking it easy"
        case ..<0.6: "is keeping busy"
        case ..<0.9: "is working hard"
        default: "is flat out"
        }
    }

    static func percent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }
    static func bytes(_ value: Double) -> String { Int64(value).formatted(.byteCount(style: .binary, spellsOutZero: false)) }
    static func rate(_ value: Double) -> String { Int64(value).formatted(.byteCount(style: .decimal, spellsOutZero: false)) + "/s" }

    static func duration(_ seconds: TimeInterval) -> String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 3600 ? [.minutes, .seconds] : [.days, .hours, .minutes]
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: .wide, maximumUnitCount: 2))
    }

    /// A round number above the peak, so the scale doesn't change with every sample.
    static func scale(_ peak: Double) -> Double {
        let peak = max(peak * 1.1, 10_000), power = pow(10, floor(log10(peak)))
        return ([1, 2, 5].map { $0 * power }.first { $0 >= peak }) ?? 10 * power
    }
}
