import SSHineCore
import Darwin
import Foundation

/// Options for development. A normal launch has none.
///   --ssh-dir <folder>   use this folder instead of ~/.ssh, and keep the app's state in it
///   --print-timings      print how long the server list took to appear
///   --offline            behave as if this Mac had no network connection
struct LaunchOptions {
    let paths: SSHPaths
    let stateFolder: String
    let printsTimings: Bool
    let pretendsToBeOffline: Bool

    static let current = LaunchOptions(arguments: CommandLine.arguments)

    init(arguments: [String]) {
        if let index = arguments.firstIndex(of: "--ssh-dir"), index + 1 < arguments.count {
            paths = .override(arguments[index + 1])
            stateFolder = paths.folder + "/sshine-state"
        } else {
            paths = .standard
            stateFolder = URL.applicationSupportDirectory.appending(path: "SSHine").path
        }
        printsTimings = arguments.contains("--print-timings")
        pretendsToBeOffline = arguments.contains("--offline")
    }

    func printTiming(_ event: String) {
        guard printsTimings else { return }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return }
        let start = info.kp_proc.p_starttime
        let elapsed = Date.now.timeIntervalSince1970 - (Double(start.tv_sec) + Double(start.tv_usec) / 1e6)
        FileHandle.standardError.write(Data("\(event): \(Int(elapsed * 1000)) ms after launch\n".utf8))
    }
}
