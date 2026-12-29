import Foundation

public enum RebootNeed: Hashable, Sendable {
    case needed(String)
    case notNeeded(String)
    /// Said plainly rather than guessed at.
    case unknown(String)

    public var isUnknown: Bool { if case .unknown = self { true } else { false } }

    public var reason: String {
        switch self { case .needed(let text), .notNeeded(let text), .unknown(let text): text }
    }
}

/// What a login check learned about a server.
public struct SystemReport: Hashable, Sendable {
    /// What `uname -s` says, such as "Linux".
    public let system: String
    /// "Debian GNU/Linux 13 (trixie)", or the system if it has no such name.
    public let name: String
    public let kernel: String
    public let machine: String
    public let reboot: RebootNeed
    public var isLinux: Bool { system == "Linux" }
}

/// Finds out whether a server is waiting for a reboot, without sudo. The script only gathers facts,
/// and the decision is made here, where it can be tested.
public enum RebootCheck {
    /// Sourcing os-release is how it's meant to be read. Commands get no input, because the script itself arrives that way.
    public static let script = #"""
    {
    LC_ALL=C; export LC_ALL
    p() { printf '%s=%s\n' "$1" "$2"; }
    has() { command -v "$1" >/dev/null 2>&1; }
    echo 'bright-ssh check 1'
    p system "$(uname -s)"; p kernel "$(uname -r)"; p build "$(uname -v)"; p machine "$(uname -m)"
    family=
    if [ -r /etc/os-release ]; then
      . /etc/os-release
      p name "$PRETTY_NAME"; p id "$ID"; family=" $ID $ID_LIKE "
    fi
    for f in /run/reboot-required /var/run/reboot-required; do
      if [ -e "$f" ]; then
        p flag "$f"
        [ -r "$f.pkgs" ] && sort -u "$f.pkgs" | head -n 20 | while read -r x; do p package "$x"; done
        break
      fi
    done
    c=
    [ -r /run/systemd/container ] && read -r c </run/systemd/container
    [ -z "$c" ] && [ -e /.dockerenv ] && c=docker
    [ -z "$c" ] && [ -e /run/.containerenv ] && c=podman
    [ -z "$c" ] && grep -q '^lxcfs ' /proc/mounts 2>/dev/null && c=lxc
    [ -z "$c" ] && has systemd-detect-virt && c=$(systemd-detect-virt -c 2>/dev/null </dev/null)
    p container "$c"
    [ -e /run/ostree-booted ] && p image yes
    for f in /boot/vmlinu[xz]-* /lib/modules/*/vmlinuz; do [ -e "$f" ] && p kernelfile "$f"; done
    for f in /lib/modules/*/kernel; do [ -d "$f" ] && p modules "$f"; done
    [ -r /etc/kernel/proxmox-boot-pin ] && p pinned "$(head -n 1 /etc/kernel/proxmox-boot-pin)"
    has dpkg-query && p packaged "$(dpkg-query -W -f '${Version}' "linux-image-$(uname -r)" 2>/dev/null </dev/null)"
    case $family in *" rhel "*|*" fedora "*|*" centos "*)
      r=
      if has dnf; then
        # As a normal user dnf keeps logs and locks in /var/tmp. The logs go to a folder that's removed again.
        # Its own folder goes too, but only if this made it.
        d="/var/tmp/dnf-$(id -un)-"; old=; for f in "$d"*; do [ -e "$f" ] && old=1; done
        t=$(mktemp -d) && r=$(dnf -q -C --disablerepo='*' --setopt=cachedir="$t" --setopt=logdir="$t" needs-restarting -r 2>&1 </dev/null)
        [ -n "$t" ] && rm -rf "$t"
        [ -z "$old" ] && { rm -f "$d"*/locks/*; rmdir "$d"*/locks "$d"*; } 2>/dev/null
      elif has needs-restarting; then r=$(needs-restarting -r 2>&1 </dev/null); fi
      # Its exit status is the same for "reboot needed" and "no such command", so only the words count.
      case $r in
        *'Reboot is required'*) p restart yes; printf '%s\n' "$r" | sed -n 's/^  \* /package=/p' | head -n 20;;
        *'Reboot should not be necessary'*) p restart no;;
      esac;;
    esac
    echo 'bright-ssh end'
    }
    exit 0
    """# + "\n"

    /// Nil if the answer isn't complete, for example from an account that isn't allowed to run commands.
    public static func read(_ output: String) -> SystemReport? {
        var lines = output.split(whereSeparator: \.isNewline).prefix(5000).map { InputCheck.printable($0, limit: 400) }
        // Shell start-up files may have printed something first.
        guard let start = lines.firstIndex(of: "bright-ssh check 1"), let end = lines.lastIndex(of: "bright-ssh end"), start < end else { return nil }
        lines = Array(lines[(start + 1)..<end])
        var facts: [String: [String]] = [:]
        for line in lines {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { facts[String(line[..<equals]), default: []].append(value) }
        }
        guard let system = facts["system"]?.first, let kernel = facts["kernel"]?.first else { return nil }
        return SystemReport(system: system, name: facts["name"]?.first ?? system, kernel: kernel,
                            machine: facts["machine"]?.first ?? "", reboot: decide(system: system, kernel: kernel, facts))
    }

    private static func decide(system: String, kernel: String, _ facts: [String: [String]]) -> RebootNeed {
        guard system == "Linux" else { return .unknown("Bright SSH can only tell on Linux, and this server runs \(system).") }
        let packages = facts["package"] ?? []
        if let flag = facts["flag"]?.first {
            return .needed("\(flag) is there" + (packages.isEmpty ? "." : ", because of \(list(packages))."))
        }
        let restart = facts["restart"]?.first
        if restart == "yes" { return .needed("needs-restarting asks for it" + (packages.isEmpty ? "." : ", because of \(list(packages)).")) }
        let quiet = restart == "no" ? RebootNeed.notNeeded("needs-restarting says no.") : nil

        let container = facts["container"]?.first
        if let container, container != "none" {
            return quiet ?? .unknown("It's a container (\(container)), so its kernel belongs to the machine it runs on.")
        }
        if facts["image"] != nil {
            return quiet ?? .unknown("It updates as a whole image, which Bright SSH can't check.")
        }
        let comparison = compareKernels(running: kernel, facts)
        // needs-restarting doesn't know about every kernel package, so a newer kernel still counts.
        if case .needed = comparison { return comparison }
        return quiet ?? comparison
    }

    private static func compareKernels(running: String, _ facts: [String: [String]]) -> RebootNeed {
        var installed = (facts["kernelfile"] ?? []).compactMap { path -> String? in
            let name = path.split(separator: "/").map(String.init)
            if path.hasPrefix("/lib/modules/") { return name.count == 4 ? name[2] : nil }
            return name.last?.split(separator: "-", maxSplits: 1).last.map(String.init)
        }
        // Folders of removed kernels can stay behind, so they only count if there's nothing better.
        if installed.isEmpty {
            installed = (facts["modules"] ?? []).compactMap { $0.split(separator: "/").dropFirst(2).first.map(String.init) }
        }
        // Rescue images and symlinks without a version, such as "vmlinuz-linux" on Arch.
        installed = installed.filter { $0.first?.isNumber == true && !$0.hasPrefix("0-rescue") }.removingDuplicates()
        guard !installed.isEmpty else { return .unknown("Bright SSH found no installed kernels to compare with the running one, \(running).") }

        if let pinned = facts["pinned"]?.first {
            return pinned == running ? .notNeeded("The kernel it's pinned to, \(running), is running.")
                : .needed("It's pinned to kernel \(pinned) but \(running) is running.")
        }
        let own = KernelVersion(running)
        let newer = installed.map(KernelVersion.init).filter { own < $0 }
        if let newest = newer.filter({ $0.flavour == own.flavour }).max() {
            return .needed("Kernel \(newest.text) is installed but \(running) is running.")
        }
        if !installed.contains(running) {
            // These delete the old kernel's files when they install a new one.
            if ["arch", "alpine", "manjaro", "endeavouros", "archarm"].contains(facts["id"]?.first) {
                return .needed("An update has replaced the running kernel, \(running).")
            }
            return .unknown("The running kernel, \(running), isn't one of those installed.")
        }
        if let other = newer.max() {
            return .unknown("Kernel \(other.text) is installed, but it's a different kind from the running one, \(running).")
        }
        // Debian can fix a kernel without changing its name. The build text then has the version that's really running.
        if let build = facts["build"]?.first, let match = build.firstMatch(of: /Debian (\S+) \(/), let packaged = facts["packaged"]?.first,
           packaged != String(match.1) {
            return .needed("Kernel package \(packaged) is installed but \(match.1) is running.")
        }
        return .notNeeded("The newest installed kernel, \(running), is running.")
    }

    private static func list(_ names: [String]) -> String {
        let shown = names.removingDuplicates().prefix(3), more = names.removingDuplicates().count - shown.count
        return shown.joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
    }
}

/// Compares kernel releases the way package managers do.
struct KernelVersion: Comparable {
    let text: String
    /// "amd64", "cloud-amd64", "generic", "rpi-2712": several kinds can be installed side by side.
    let flavour: String
    private let parts: [Part]

    private enum Part: Equatable { case number(Int), word(String) }

    init(_ text: String) {
        self.text = text
        if let match = text.firstMatch(of: /-([A-Za-z].*)$/) {
            flavour = String(match.1)
        } else if let match = text.firstMatch(of: /\.(?:x86_64|aarch64|ppc64le|s390x)(\+.+)$/) {
            // Fedora and its relatives end with the architecture, and add "+rt" or "+64k" for special ones.
            flavour = String(match.1)
        } else {
            flavour = text.hasSuffix("+") ? "+" : ""
        }
        let version = flavour.isEmpty ? text[...] : text.dropLast(flavour.count)
        parts = version.matches(of: /[0-9]+|[A-Za-z]+/).map { match in Int(match.0).map(Part.number) ?? .word(String(match.0)) }
    }

    static func < (left: KernelVersion, right: KernelVersion) -> Bool {
        for (a, b) in zip(left.parts, right.parts) where a != b {
            switch (a, b) {
            case (.number(let a), .number(let b)): return a < b
            case (.word(let a), .word(let b)): return a < b
            // As in rpm, "55.9" is newer than "55.el10".
            case (.word, .number): return true
            case (.number, .word): return false
            }
        }
        return left.parts.count < right.parts.count
    }

    static func == (left: KernelVersion, right: KernelVersion) -> Bool { left.parts == right.parts }
}
