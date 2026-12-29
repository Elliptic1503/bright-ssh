import Foundation

/// The live numbers for one moment, ready to draw.
public struct StatsFrame: Hashable, Sendable {
    public struct Usage: Hashable, Sendable {
        public var used: Double, total: Double
        public init(used: Double, total: Double) { self.used = used; self.total = total }
        /// 0 to 1. Zero if there's nothing to use, such as a server without swap.
        public var fraction: Double { total > 0 ? min(1, max(0, used / total)) : 0 }
    }

    public struct Disk: Hashable, Sendable, Identifiable {
        public var mount: String, space: Usage
        public var id: String { mount }
        public init(mount: String, space: Usage) { self.mount = mount; self.space = space }
    }

    public var date: Date
    /// 0 to 1, over all cores and for each of them.
    public var cpu: Double, cores: [Double]
    /// In bytes.
    public var memory: Usage, swap: Usage
    /// Over 1, 5 and 15 minutes.
    public var load: [Double]
    /// Bytes per second.
    public var download: Double, upload: Double
    public var uptime: TimeInterval
    public var disks: [Disk]

    public init(date: Date, cpu: Double, cores: [Double], memory: Usage, swap: Usage, load: [Double], download: Double, upload: Double,
                uptime: TimeInterval, disks: [Disk]) {
        self.date = date; self.cpu = cpu; self.cores = cores; self.memory = memory; self.swap = swap; self.load = load
        self.download = download; self.upload = upload; self.uptime = uptime; self.disks = disks
    }
}

/// Reads /proc through a small sh loop on the server. The app asks for each sample with an empty line,
/// so a closed connection ends the loop, and a slow server is never sent more than it can answer.
enum StatsScript {
    static let hello = "bright-ssh stats 1 ", end = "@end"

    /// Two small programs per sample. The disks change slowly, so they're read every 15th time.
    static let text = #"""
    {
    LC_ALL=C; export LC_ALL
    s=$(uname -s)
    echo "bright-ssh stats 1 $s"
    [ "$s" = Linux ] || exit 0
    n=0
    while read -r x; do
      echo @table; grep -hE '^(cpu|(Mem(Total|Free|Available)|Buffers|Cached|SReclaimable|Swap(Total|Free)):)' /proc/stat /proc/meminfo </dev/null
      echo @flow; cat /proc/loadavg /proc/uptime /proc/net/dev </dev/null
      if [ "$n" -eq 0 ]; then
        n=15
        echo @cards; for i in /sys/class/net/*; do [ -e "$i/device" ] && echo "${i##*/}"; done
        echo @routes; cat /proc/net/route </dev/null 2>/dev/null
        echo @mounts; grep -E '^[^ ]+ (/|[^ ]+ (ext[234]|xfs|btrfs|zfs|f2fs|jfs|bcachefs|vfat|exfat|ntfs3?|fuseblk|ubifs)) ' /proc/mounts </dev/null
        echo @df; df -Pkl </dev/null 2>/dev/null || timeout 5 df -Pk </dev/null 2>/dev/null
      fi
      n=$((n-1))
      echo @end
    done
    exit 0
    }
    """# + "\n"
}

/// Turns the script's raw counters into rates. Everything in them comes from the server, so nothing is assumed to make sense.
struct StatsParser {
    private struct Ticks { var busy: Double, total: Double }
    private var lastCPU: [String: Ticks] = [:]
    private var lastBytes: [String: (received: Double, sent: Double)] = [:]
    private var lastUptime: Double?
    private var cards: Set<String> = []
    private var defaultRoutes: Set<String> = []
    private var disks: [StatsFrame.Disk] = []

    /// Nil for the first sample, which only gives the counters something to be compared with.
    mutating func read(_ lines: [String], at date: Date) -> StatsFrame? {
        var sections: [String: [String]] = [:], section = ""
        for line in lines { if line.hasPrefix("@") { section = line } else { sections[section, default: []].append(line) } }

        var cpu: [String: Ticks] = [:], coreNames: [String] = [], memory: [String: Double] = [:]
        for line in sections["@table"] ?? [] {
            let words = line.split(separator: " ")
            guard let name = words.first else { continue }
            if name.hasPrefix("cpu") {
                // user nice system idle iowait irq softirq steal. Guest time is already part of user.
                let numbers = words.dropFirst().prefix(8).map { Double($0) ?? 0 }
                guard numbers.count >= 4 else { continue }
                let idle = numbers[3] + (numbers.count > 4 ? numbers[4] : 0), stolen = numbers.count > 7 ? numbers[7] : 0
                let total = numbers.reduce(0, +)
                cpu[String(name)] = Ticks(busy: total - idle - stolen, total: total)
                if name != "cpu", coreNames.count < 1024 { coreNames.append(String(name)) }
            } else if words.count >= 2, let value = Double(words[1]), value.isFinite {
                memory[String(name.dropLast())] = value * 1024
            }
        }
        let flow = sections["@flow"] ?? []
        guard flow.count >= 2, let uptime = flow[1].split(separator: " ").first.flatMap({ Double($0) }), uptime.isFinite, !cpu.isEmpty else { return nil }
        let load = flow[0].split(separator: " ").prefix(3).map { Double($0) ?? 0 }
        var bytes: [String: (received: Double, sent: Double)] = [:]
        for line in flow.dropFirst(2) {
            // "eth0:123" has no space after the colon on old kernels.
            guard let colon = line.lastIndex(of: ":") else { continue }
            let numbers = line[line.index(after: colon)...].split(separator: " ").map { Double($0) ?? 0 }
            if numbers.count >= 9 { bytes[line[..<colon].trimmingCharacters(in: .whitespaces)] = (numbers[0], numbers[8]) }
        }
        if let names = sections["@cards"] { cards = Set(names) }
        if let routes = sections["@routes"] {
            defaultRoutes = Set(routes.compactMap { line in
                let words = line.split(whereSeparator: \.isWhitespace)
                return words.count > 1 && words[1] == "00000000" ? String(words[0]) : nil
            })
        }
        if let table = sections["@df"] { disks = Self.disks(df: table, mounts: sections["@mounts"] ?? []) }

        // The server's own clock, so a slow connection doesn't distort the rates.
        let elapsed = lastUptime.map { uptime - $0 } ?? 0
        defer { lastCPU = cpu; lastBytes = bytes; lastUptime = uptime }
        guard elapsed > 0 else { return nil }

        func busy(_ name: String) -> Double {
            guard let now = cpu[name], let before = lastCPU[name], now.total > before.total else { return 0 }
            return min(1, max(0, (now.busy - before.busy) / (now.total - before.total)))
        }
        var received = 0.0, sent = 0.0
        for name in counted(bytes.keys) {
            guard let now = bytes[name], let before = lastBytes[name] else { continue }
            received += max(0, now.received - before.received)
            sent += max(0, now.sent - before.sent)
        }
        let total = memory["MemTotal"] ?? 0, swap = memory["SwapTotal"] ?? 0
        let available = memory["MemAvailable"] ?? ["MemFree", "Buffers", "Cached", "SReclaimable"].reduce(0) { $0 + (memory[$1] ?? 0) }
        return StatsFrame(
            date: date, cpu: busy("cpu"), cores: coreNames.map(busy),
            memory: .init(used: max(0, total - available), total: total),
            swap: .init(used: max(0, swap - (memory["SwapFree"] ?? 0)), total: swap),
            load: load, download: received / elapsed, upload: sent / elapsed, uptime: uptime, disks: disks)
    }

    /// Real network cards. Bridges and containers would count the same traffic twice.
    private func counted(_ names: some Sequence<String>) -> [String] {
        let known = names.filter { $0 != "lo" }
        for chosen in [cards, defaultRoutes] {
            let matching = known.filter(chosen.contains)
            if !matching.isEmpty { return matching }
        }
        return known
    }

    private static func disks(df: [String], mounts: [String]) -> [StatsFrame.Disk] {
        // /proc/mounts writes a space as \040. Docker mounts single files, which aren't disks.
        let real = Set(mounts.compactMap { $0.split(separator: " ").dropFirst().first.map { unescape(String($0)) } })
            .subtracting(["/etc/hosts", "/etc/hostname", "/etc/resolv.conf"]).union(["/"])
        var seen: Set<String> = [], disks: [StatsFrame.Disk] = []
        for line in df {
            // The names at both ends can contain spaces, but the numbers in the middle can't.
            guard let match = line.firstMatch(of: /^(.+?) +(\d+) +(\d+) +(\d+) +\S+ +(\/.*)$/),
                  let used = Double(match.3), let free = Double(match.4), used + free > 0, real.contains(String(match.5)) else { continue }
            // A disk mounted in several places is still one disk. The first is nearly always the main one.
            guard seen.insert("\(match.1) \(match.2)").inserted else { continue }
            // What's kept back for root isn't free, so this gives the same percentage as df.
            disks.append(.init(mount: InputCheck.printable(match.5, limit: 200), space: .init(used: used * 1024, total: (used + free) * 1024)))
        }
        return Array(disks.sorted { $0.mount.localizedStandardCompare($1.mount) == .orderedAscending }.prefix(100))
    }

    private static func unescape(_ text: String) -> String {
        text.replacing(/\\([0-7]{3})/) { match in UInt8(match.1, radix: 8).map { String(UnicodeScalar($0)) } ?? String(match.0) }
    }
}

/// What a dashboard hears from its server.
public enum StatsUpdate: Sendable {
    case connected
    case frame(StatsFrame)
    /// Not Linux, so there's nothing to read.
    case unsupported(system: String)
    /// Stopped for good. Someone has to do something first.
    case stopped(LoginProblem)
    /// The connection was lost or couldn't be made, and will be tried again then.
    case waiting(LoginProblem, until: Date)
}

extension ConnectionPool {
    /// Live numbers for as long as someone listens. When they stop, so does the loop on the server.
    public nonisolated func stats(for target: SSHTarget, every interval: TimeInterval = 2) -> AsyncStream<StatsUpdate> {
        AsyncStream { continuation in
            let task = Task {
                var failures = 0
                while !Task.isCancelled {
                    do {
                        if let system = try await readStats(target, interval, { update in
                            if case .frame = update { failures = 0 }
                            continuation.yield(update)
                        }) { continuation.yield(.unsupported(system: system)); break }
                    } catch {
                        guard !Task.isCancelled else { break }
                        let problem = error as? LoginProblem ?? .failed(error.localizedDescription)
                        if problem.needsUser { continuation.yield(.stopped(problem)); break }
                        // Gently at first, then every minute.
                        let wait = [3.0, 10, 30, 60][min(failures, 3)]
                        failures += 1
                        continuation.yield(.waiting(problem, until: .now.addingTimeInterval(wait)))
                        try? await Task.sleep(for: .seconds(wait))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Returns the name of the system if it isn't Linux. Otherwise runs until the connection ends.
    private nonisolated func readStats(_ target: SSHTarget, _ interval: TimeInterval, _ report: (StatsUpdate) -> Void) async throws -> String? {
        let shell = try await startShell(on: target)
        // Runs on cancellation too, because waiting for a line ends then.
        defer { shell.stop() }
        shell.send(StatsScript.text)
        var parser = StatsParser(), lines: [String] = [], size = 0, isReady = false
        let gaveUp = Locked(false)
        var watchdog = Self.watch(shell, for: 20, gaveUp)
        defer { watchdog.cancel() }
        for await line in shell.lines {
            if !isReady {
                guard line.hasPrefix(StatsScript.hello) else { continue }
                let system = InputCheck.printable(line.dropFirst(StatsScript.hello.count), limit: 40)
                guard system == "Linux" else { return system }
                isReady = true
                report(.connected)
            } else if line == StatsScript.end {
                if let frame = parser.read(lines, at: .now) {
                    report(.frame(frame))
                    watchdog.cancel()
                    try await Task.sleep(for: .seconds(interval))
                } else {
                    // The first sample needs a second one before there's anything to show.
                    try await Task.sleep(for: .seconds(0.5))
                }
                lines = []; size = 0
            } else {
                size += line.utf8.count
                guard size < 4 << 20 else { throw LoginProblem.failed("The server sent far more than expected.") }
                lines.append(line)
                continue
            }
            watchdog.cancel()
            watchdog = Self.watch(shell, for: 15, gaveUp)
            shell.send("\n")
        }
        try Task.checkCancellation()
        // Others may still be using the connection, so it's only closed if it seems dead.
        if gaveUp.value || !isReady { await close(target) }
        throw gaveUp.value ? LoginProblem.failed("The server stopped answering.") : isReady ? .failed("The connection was lost.") : shell.problem
    }

    /// Ends a shell that has stopped answering.
    private static func watch(_ shell: RemoteShell, for seconds: TimeInterval, _ gaveUp: Locked<Bool>) -> Task<Void, Never> {
        Task { do { try await Task.sleep(for: .seconds(seconds)); gaveUp.value = true; shell.kill() } catch {} }
    }
}
