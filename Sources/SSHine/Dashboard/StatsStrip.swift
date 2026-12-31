import SSHineCore
import SwiftUI

/// The most important numbers in one line above a terminal.
struct StatsStrip: View {
    @Environment(AppModel.self) private var model
    let stats: LiveStats
    let pane: TerminalPane

    var body: some View {
        HStack(spacing: 14) {
            if stats.phase == .live, let frame = stats.latest {
                // A narrow pane shows fewer numbers rather than squeezed ones.
                ViewThatFits(in: .horizontal) {
                    numbers(frame, 6)
                    numbers(frame, 4)
                    numbers(frame, 2)
                    numbers(frame, 1)
                }
            } else { message }
            Spacer(minLength: 0)
            Button("Open Dashboard", systemImage: "arrow.up.left.and.arrow.down.right") {
                if let server = model.server(pane.serverID) { model.deck.openDashboard(server) }
            }
            .help("Open the full dashboard")
            Button("Hide Live Stats", systemImage: "xmark") { pane.toggleStats() }.help("Hide the live numbers (⇧⌘B)")
        }
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .font(.caption).monospacedDigit().lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func numbers(_ frame: StatsFrame, _ count: Int) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                SunGauge(cpu: frame.cpu, cores: frame.cores).frame(width: 22, height: 22)
                Text(DashboardView.percent(frame.cpu)).frame(width: 32, alignment: .leading)
            }
            .help("CPU: \(DashboardView.percent(frame.cpu)) of \(frame.cores.count) cores")
            if count > 1 {
                HStack(spacing: 5) {
                    Image(systemName: "memorychip").foregroundStyle(.secondary)
                    UsageBar(fraction: frame.memory.fraction, colour: StatsColour.memory, height: 6).frame(width: 46)
                    Text(DashboardView.percent(frame.memory.fraction))
                }
                .help("Memory: \(DashboardView.bytes(frame.memory.used)) of \(DashboardView.bytes(frame.memory.total))")
            }
            if count > 2 {
                item("scalemass", frame.load.first.map { $0.formatted(.number.precision(.fractionLength(2))) } ?? "", "Load over 1, 5 and 15 minutes: \(frame.load.map { $0.formatted(.number.precision(.fractionLength(2))) }.joined(separator: ", "))")
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down").foregroundStyle(StatsColour.download)
                    Text(DashboardView.rate(frame.download)).frame(width: 64, alignment: .leading)
                    Image(systemName: "arrow.up").foregroundStyle(StatsColour.upload)
                    Text(DashboardView.rate(frame.upload)).frame(width: 64, alignment: .leading)
                }
                .help("Download and upload")
            }
            if count > 4 {
                if let fullest = frame.disks.max(by: { $0.space.fraction < $1.space.fraction }) {
                    item(fullest.space.fraction >= 0.9 ? "exclamationmark.triangle.fill" : "internaldrive", DashboardView.percent(fullest.space.fraction),
                         "\(fullest.mount) is the fullest disk")
                }
                item("clock", "up \(DashboardView.duration(frame.uptime))", "Time since the last start")
            }
            if case .needed(let reason) = stats.system?.reboot {
                Label("Reboot needed", systemImage: Concern.Kind.rebootNeeded.symbol).labelStyle(.titleAndIcon).help(reason)
            }
        }
        .fixedSize()
    }

    private func item(_ symbol: String, _ text: String, _ help: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text)
        }
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(help): \(text)")
    }

    @ViewBuilder private var message: some View {
        switch stats.phase {
        case .connecting, .live: Text("Logging in for the live numbers…").foregroundStyle(.secondary)
        case .unsupported(let system): Text("Live numbers need Linux, and this server runs \(system).").foregroundStyle(.secondary)
        case .waiting(let problem, _): Text(problem.explanation + " Trying again soon.").foregroundStyle(.secondary).help(problem.explanation)
        case .stopped(let problem):
            Label(problem.explanation, systemImage: "exclamationmark.triangle.fill").labelStyle(.titleAndIcon).help(problem.explanation)
            Button("Try Again") { stats.retry() }.buttonStyle(.link)
        }
    }
}
