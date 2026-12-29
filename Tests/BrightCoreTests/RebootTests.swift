import Foundation
import Testing
@testable import BrightCore

/// What the script prints, with only the lines that matter to each test.
private func reboot(_ facts: String, kernel: String = "6.12.41+deb13-amd64", system: String = "Linux") -> RebootNeed? {
    RebootCheck.read("bright-ssh check 1\nsystem=\(system)\nkernel=\(kernel)\n\(facts)\nbright-ssh end\n")?.reboot
}
private func isNeeded(_ need: RebootNeed?) -> Bool { if case .needed = need { true } else { false } }
private func isNotNeeded(_ need: RebootNeed?) -> Bool { if case .notNeeded = need { true } else { false } }

@Suite struct RebootTests {
    @Test func theFlagFileWins() {
        #expect(reboot("flag=/run/reboot-required\npackage=linux-image-6.12.43\npackage=libc6\ncontainer=lxc")
            == .needed("/run/reboot-required is there, because of linux-image-6.12.43, libc6."))
        #expect(reboot("flag=/run/reboot-required") == .needed("/run/reboot-required is there."))
    }

    /// Debian without the package that writes the flag file.
    @Test func aMissingFlagFileProvesNothing() {
        let old = "kernelfile=/boot/vmlinuz-6.12.41+deb13-amd64", new = "kernelfile=/boot/vmlinuz-6.12.43+deb13-amd64"
        #expect(reboot("\(old)\n\(new)") == .needed("Kernel 6.12.43+deb13-amd64 is installed but 6.12.41+deb13-amd64 is running."))
        #expect(isNotNeeded(reboot(old)))
        #expect(isNotNeeded(reboot("kernelfile=/boot/vmlinuz-6.12.38+deb13-amd64\n\(old)")))
        #expect(reboot("id=debian")?.isUnknown == true, "no kernels found")
    }

    @Test(arguments: [
        // Running, installed, expected
        ("6.8.0-9-generic", ["6.8.0-9-generic", "6.8.0-31-generic"], true),
        ("6.8.0-31-generic", ["6.8.0-9-generic", "6.8.0-31-generic"], false),
        ("6.1.0-37-amd64", ["6.1.0-37-amd64", "6.12.41+deb13-amd64"], true),
        ("5.14.0-427.13.1.el9_4.x86_64", ["5.14.0-427.13.1.el9_4.x86_64", "5.14.0-427.9.1.el9_4.x86_64", "0-rescue-0a1b"], false),
        ("5.14.0-427.el9.x86_64", ["5.14.0-427.el9.x86_64", "5.14.0-427.13.1.el9_4.x86_64"], true),
        ("6.8.12-4-pve", ["6.8.12-4-pve", "6.8.12-15-pve"], true),
        // Raspberry Pi OS installs a kernel for every model.
        ("6.6.51+rpt-rpi-v8", ["6.6.51+rpt-rpi-v8", "6.6.51+rpt-rpi-2712"], false),
        ("6.6.51+rpt-rpi-2712", ["6.6.51+rpt-rpi-2712", "6.6.62+rpt-rpi-2712"], true),
        ("6.4.0-150600.21-default", ["6.4.0-150600.21-default", "6.4.0-150600.23.25-default"], true),
    ]) func comparesKernels(running: String, installed: [String], needed: Bool) {
        let result = reboot(installed.map { "kernelfile=/boot/vmlinuz-\($0)" }.joined(separator: "\n"), kernel: running)
        #expect(needed ? isNeeded(result) : isNotNeeded(result), "\(String(describing: result))")
    }

    @Test func saysUnknownWhenItCantBeSure() {
        #expect(reboot("kernelfile=/boot/vmlinuz-6.12.41+deb13-amd64\nkernelfile=/boot/vmlinuz-6.12.43+deb13-cloud-amd64")?.isUnknown == true, "another kind of kernel")
        #expect(reboot("kernelfile=/boot/vmlinuz-6.12.30+deb13-amd64")?.isUnknown == true, "a kernel supplied by the host")
        #expect(reboot("container=lxc\nkernelfile=/boot/vmlinuz-6.99.0-amd64")?.isUnknown == true, "a container's kernel isn't its own")
        #expect(reboot("image=yes\nkernelfile=/lib/modules/6.12.41+deb13-amd64/vmlinuz")?.isUnknown == true)
        #expect(reboot("", kernel: "24.6.0", system: "Darwin")?.isUnknown == true)
    }

    @Test func archReplacesTheRunningKernel() {
        let files = "kernelfile=/boot/vmlinuz-linux\nkernelfile=/lib/modules/6.10.5-arch2-1/vmlinuz"
        #expect(isNeeded(reboot("id=arch\n\(files)", kernel: "6.10.5-arch1-1")))
        #expect(isNotNeeded(reboot("id=arch\n\(files)", kernel: "6.10.5-arch2-1")))
    }

    @Test func foldersOfRemovedKernelsDontCount() {
        let kernel = "kernelfile=/boot/vmlinuz-6.8.0-31-generic", leftover = "modules=/lib/modules/6.8.0-99-generic/kernel"
        #expect(isNotNeeded(reboot("\(kernel)\n\(leftover)", kernel: "6.8.0-31-generic")))
        #expect(isNeeded(reboot(leftover + "\nmodules=/lib/modules/6.8.0-31-generic/kernel", kernel: "6.8.0-31-generic")), "unless there's nothing better")
    }

    @Test func rhelToolIsTrustedByItsWords() {
        #expect(reboot("restart=yes\npackage=glibc\npackage=systemd") == .needed("needs-restarting asks for it, because of glibc, systemd."))
        #expect(isNotNeeded(reboot("restart=no")))
        #expect(isNotNeeded(reboot("restart=no\ncontainer=docker")))
        // It doesn't know every kernel package.
        #expect(isNeeded(reboot("restart=no\nkernelfile=/boot/vmlinuz-6.12.41+deb13-amd64\nkernelfile=/boot/vmlinuz-6.12.43+deb13-amd64")))
    }

    @Test func noticesAFixedKernelWithTheSameName() {
        let facts = "kernelfile=/boot/vmlinuz-6.1.0-37-amd64\nbuild=#1 SMP PREEMPT_DYNAMIC Debian 6.1.140-1 (2025-05-22)\n"
        #expect(isNeeded(reboot(facts + "packaged=6.1.147-1", kernel: "6.1.0-37-amd64")))
        #expect(isNotNeeded(reboot(facts + "packaged=6.1.140-1", kernel: "6.1.0-37-amd64")))
        #expect(isNotNeeded(reboot(facts, kernel: "6.1.0-37-amd64")))
    }

    @Test func followsAPinnedKernel() {
        let kernels = "kernelfile=/boot/vmlinuz-6.8.12-4-pve\nkernelfile=/boot/vmlinuz-6.8.12-15-pve\n"
        #expect(isNotNeeded(reboot(kernels + "pinned=6.8.12-4-pve", kernel: "6.8.12-4-pve")))
        #expect(isNeeded(reboot(kernels + "pinned=6.8.12-4-pve", kernel: "6.8.12-15-pve")))
    }

    @Test func ignoresNoiseAndIncompleteAnswers() {
        let body = "bright-ssh check 1\nsystem=Linux\nkernel=6.1\nname=Debian\u{1B}[31m\nflag=/run/reboot-required\n"
        #expect(RebootCheck.read(body) == nil, "cut off, so nothing in it can be trusted")
        #expect(RebootCheck.read("This service allows sftp connections only.\n") == nil)
        let report = RebootCheck.read("Welcome to nothing=special\n" + body + "bright-ssh end\nbye")
        #expect(report?.name == "Debian[31m" && isNeeded(report?.reboot))
    }
}
