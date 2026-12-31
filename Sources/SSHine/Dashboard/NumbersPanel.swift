import SSHineCore
import SwiftUI

/// The live numbers of the server whose terminal has the keyboard, next to that terminal.
struct NumbersPanel: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane
    /// Below the terminal there's more room across than down.
    let isWide: Bool
    @State private var isHovering = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.gap) {
                Text(pane.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Text("Live numbers").foregroundStyle(.quiet).lineLimit(1)
                Spacer(minLength: 0)
                Button("Hide Live Numbers", systemImage: "xmark") { model.deck.toggleNumbers() }
                    .labelStyle(.iconOnly).font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(.quiet)
                    .frame(width: 16, height: Height.paneHeader).contentShape(.rect).help("Hide live numbers (⌘B)")
                    .opacity(isHovering ? 1 : 0)
            }
            .font(.callout)
            .padding(.leading, Space.m).padding(.trailing, Space.gap)
            .frame(height: Height.paneHeader)
            .onHover { isHovering = $0 }
            if let stats = pane.stats {
                LiveNumbers(stats: stats, server: model.server(pane.serverID), isWide: isWide).id(ObjectIdentifier(stats))
            } else {
                NumbersMessage(title: pane.hasEnded ? "\(pane.name) isn't connected" : "Waiting for the login to \(pane.name)", text: "Its numbers appear once you're logged in.")
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain).accessibilityLabel("Live numbers of \(pane.name)")
    }
}

private struct NumbersMessage<Actions: View>: View {
    let title: String, text: String
    let actions: Actions

    init(title: String, text: String, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        (self.title, self.text, self.actions) = (title, text, actions())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(title).font(.headline)
            if !text.isEmpty { Text(text).foregroundStyle(.quiet).textSelection(.enabled) }
            actions
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 200, maxWidth: 420, alignment: .leading)
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What presses on the server right now, then the last few minutes, then what it is.
private struct LiveNumbers: View {
    let stats: LiveStats
    let server: Server?
    let isWide: Bool
    @State private var moment: Date?
    @State private var showsAllDisks = false

    var body: some View {
        switch stats.phase {
        case .unsupported(let system):
            NumbersMessage(title: "No live numbers for \(system)", text: "They come from /proc, which only Linux has. The terminal works as usual.")
        case .stopped(let problem):
            NumbersMessage(title: "Can't log in for the numbers", text: "") { LoginProblemView(problem: problem, server: server) { stats.retry() } }
        default:
            if let frame = stats.latest { numbers(frame) } else if case .waiting(let problem, _) = stats.phase {
                NumbersMessage(title: "No numbers yet", text: problem.explanation + " SSHine keeps trying.") { Button("Try Now") { stats.retry() } }
            } else { NumbersMessage(title: "Logging in to \(stats.name)…", text: "The numbers use a login of their own.") }
        }
    }

    private func numbers(_ frame: StatsFrame) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                if case .waiting(let problem, _) = stats.phase { stopped(problem, frame.date) }
                if isWide {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: Space.l) {
                            VStack(alignment: .leading, spacing: Space.l) { gauges(frame); details(frame) }.frame(width: 232)
                            column { disks(frame.disks) }
                            column { history(frame) }
                        }
                        HStack(alignment: .top, spacing: Space.l) {
                            VStack(alignment: .leading, spacing: Space.l) { gauges(frame); details(frame) }.frame(width: 200)
                            column { disks(frame.disks); history(frame) }
                        }
                    }
                } else {
                    gauges(frame)
                    disks(frame.disks)
                    history(frame)
                    details(frame)
                }
            }
            .padding(.horizontal, Space.m + 2).padding(.top, Space.xs).padding(.bottom, Space.l)
        }
        .monospacedDigit()
        .opacity(stats.phase == .live ? 1 : 0.8)
    }

    private func column(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Space.l, content: content).frame(minWidth: 170, idealWidth: 180, maxWidth: .infinity, alignment: .topLeading)
    }

    private func stopped(_ problem: LoginProblem, _ date: Date) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Label { Text("These numbers are from \(date.formatted(date: .omitted, time: .standard))").fontWeight(.medium) } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning)
            }
            Text(problem.explanation + " SSHine keeps trying.").foregroundStyle(.quiet)
            Button("Try Now") { stats.retry() }.padding(.top, Space.xs)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Right now

    private func gauges(_ frame: StatsFrame) -> some View {
        HStack(alignment: .top, spacing: Space.m) {
            VStack(spacing: Space.gap) {
                SunGauge(value: frame.cpu).frame(maxWidth: 150)
                HStack(spacing: Space.xs) {
                    if frame.cpu >= SunGauge.limit { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning).accessibilityLabel("Flat out") }
                    Text(Self.busy(frame)).foregroundStyle(.quiet)
                }
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: Space.gap) {
                WaterGauge(level: frame.memory.fraction, amount: Self.size(frame.memory.used)).frame(maxWidth: 150)
                Text("of \(Self.size(frame.memory.total)) in use").foregroundStyle(.quiet)
            }
            .frame(maxWidth: .infinity)
        }
        .font(.callout).lineLimit(1).minimumScaleFactor(0.85)
    }

    /// Such as "2.9 of 4 cores".
    static func busy(_ frame: StatsFrame) -> String {
        let count = frame.cores.count
        guard count > 1 else { return "of 1 core" }
        let busy = frame.cpu * Double(count)
        return "\(busy.formatted(.number.precision(.fractionLength(count < 10 ? 1 : 0)))) of \(count) cores"
    }

    @ViewBuilder private func disks(_ disks: [StatsFrame.Disk]) -> some View {
        if !disks.isEmpty {
            // Full ones first. The rest stay in the server's order, so that nothing trades places as files come and go.
            let sorted = disks.filter(\.isNearlyFull) + disks.filter { !$0.isNearlyFull }, limit = 5
            VStack(alignment: .leading, spacing: Space.s) {
                Text(disks.count == 1 ? "Disk" : "Disks").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(showsAllDisks ? sorted : Array(sorted.prefix(limit))) { DiskRow(disk: $0) }
                if sorted.count > limit { Button(showsAllDisks ? "Show Fewer" : "Show All \(sorted.count)") { showsAllDisks.toggle() }.buttonStyle(.link) }
            }
        }
    }

    // MARK: History

    private func history(_ frame: StatsFrame) -> some View {
        let peak = stats.samples.lazy.map { max($0.frame.download, $0.frame.upload) }.max() ?? 0
        return VStack(alignment: .leading, spacing: Space.s) {
            Text("Last \(Int(LiveStats.window / 60)) minutes").font(.headline).accessibilityAddTraits(.isHeader)
            HistoryChart(title: "CPU", samples: stats.samples, lines: [.init(name: "CPU", colour: .primary, value: \.cpu)], top: 1, moment: $moment) { Self.percent($0.cpu) }
            CoreBars(cores: frame.cores)
            HistoryChart(title: "Memory", samples: stats.samples, lines: [.init(name: "Memory", colour: .accentColor, value: \.memory.fraction)], top: 1, moment: $moment) { Amount($0.memory).text }
            HistoryChart(title: "Network", samples: stats.samples, lines: [
                .init(name: "in", colour: .secondary, value: \.download), .init(name: "out", colour: .secondary, isMirrored: true, value: \.upload),
            ], top: Self.scale(peak), scale: Self.rate(Self.scale(peak)), moment: $moment) { "\(Self.rate($0.download)) in, \(Self.rate($0.upload)) out" }
        }
    }

    // MARK: Details

    private func details(_ frame: StatsFrame) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Space.m, verticalSpacing: Space.gap) {
            if frame.load.count == 3 {
                row("Load", frame.load.map { $0.formatted(.number.precision(.fractionLength(2))) }.joined(separator: "  "))
                    .help("Over 1, 5 and 15 minutes. At \(frame.cores.count), \(frame.cores.count == 1 ? "the core is" : "all cores are") busy.")
            }
            row("Swap", frame.swap.total > 0 ? Amount(frame.swap).text : "None")
            row("Running for", Self.duration(frame.uptime))
            if let system = stats.system {
                row("System", system.name)
                row("Kernel", system.kernel.hasSuffix(system.machine) ? system.kernel : "\(system.kernel) \(system.machine)")
                if case .needed(let reason) = system.reboot {
                    GridRow {
                        Text("Reboot").foregroundStyle(.quiet)
                        HStack(spacing: Space.xs) { MarkView(mark: .concern(.rebootNeeded)); Text("Needed") }.help(reason)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .font(.callout)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.quiet)
            Text(value).textSelection(.enabled).lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Wording

    static func percent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }
    /// In the unit that suits it.
    static func size(_ bytes: Double) -> String { Amount(.init(used: bytes, total: bytes)).total }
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

private struct DiskRow: View {
    let disk: StatsFrame.Disk

    var body: some View {
        let isFull = disk.isNearlyFull, amount = Amount(disk.space)
        VStack(alignment: .leading, spacing: Space.xs) {
            // The bar shows the rest, so in a narrow column what's left of a full one is enough.
            ViewThatFits(in: .horizontal) { labels(true); labels(!isFull) }
            UsageBar(fraction: disk.space.fraction, colour: isFull ? .warning : .secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .help("\(disk.mount): \(amount.text) used, \(LiveNumbers.size(disk.space.total - disk.space.used)) left")
    }

    private func labels(_ showsAmount: Bool) -> some View {
        HStack(spacing: Space.s) {
            Text(disk.mount).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).frame(minWidth: 40, idealWidth: 80, maxWidth: .infinity, alignment: .leading)
            if disk.isNearlyFull { left }
            if showsAmount { Text(Amount(disk.space).text).foregroundStyle(.quiet).fixedSize() }
        }
    }

    private var left: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: "exclamationmark.triangle.fill").accessibilityLabel("Nearly full")
            Text("\(LiveNumbers.size(disk.space.total - disk.space.used)) left")
        }
        .fontWeight(.medium).foregroundStyle(Color.warning).lineLimit(1).fixedSize()
    }
}
