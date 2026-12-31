import SSHineCore
import Foundation
import Observation

/// The last few minutes of one server's live numbers.
@Observable
final class LiveStats: Identifiable {
    enum Phase: Equatable {
        case connecting, live
        case unsupported(system: String)
        /// Needs someone to look at it first.
        case stopped(LoginProblem)
        case waiting(LoginProblem, until: Date)
    }

    struct Sample: Identifiable, Equatable {
        let frame: StatsFrame
        /// Goes up with each new connection, so that a graph doesn't draw a line across the gap.
        let run: Int
        var isFirst = false
        var id: Date { frame.date }
    }

    static let interval: TimeInterval = 2
    static let window: TimeInterval = 180

    let target: SSHTarget
    let name: String
    private(set) var phase = Phase.connecting
    private(set) var samples: [Sample] = []
    var latest: StatsFrame? { samples.last?.frame }
    /// What the login check at the start found out.
    var system: SystemReport? { model.logins[target]?.system }

    @ObservationIgnored var users = 0
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var isFresh = true
    @ObservationIgnored private var checkedAt = Date.distantPast

    init(target: SSHTarget, name: String, model: AppModel) {
        self.target = target
        self.name = name
        self.model = model
        start()
    }

    func start() {
        guard task == nil else { return }
        phase = .connecting
        task = Task { [weak self, pool = model.pool!, target] in
            for await update in pool.stats(for: target, every: Self.interval) {
                guard !Task.isCancelled, let self else { return }
                receive(update)
            }
        }
    }

    /// Ends the loop on the server too.
    func stop() {
        task?.cancel()
        task = nil
    }

    func retry() {
        stop()
        Task { [pool = model.pool!] in
            await pool.allow(target)
            start()
        }
    }

    private func receive(_ update: StatsUpdate) {
        switch update {
        case .connected:
            phase = .live
            run += 1
            isFresh = true
            // The connection may have been lost to a restart, so look again.
            checkedAt = .distantPast
        case .frame(let frame):
            phase = .live
            // The first one after a login mostly measures the login. It's only there to show something at once.
            samples.removeAll(where: \.isFirst)
            samples.append(Sample(frame: frame, run: run, isFirst: isFresh))
            isFresh = false
            samples.removeAll { $0.frame.date < frame.date.addingTimeInterval(-Self.window - 10) }
            model.note(frame.disks, on: target)
        case .unsupported(let system): phase = .unsupported(system: system)
        case .stopped(let problem): phase = .stopped(problem)
        case .waiting(let problem, let until): phase = .waiting(problem, until: until)
        }
        // The system and whether a reboot is pending are shown next to the numbers.
        if phase == .live, checkedAt.timeIntervalSinceNow < -model.state.loginInterval {
            checkedAt = .now
            model.checkLogin(target)
        }
    }
}
