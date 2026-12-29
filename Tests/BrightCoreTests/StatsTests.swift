import Foundation
import Testing
@testable import BrightCore

private func sample(cpu: String, uptime: Double, eth0: (Int, Int), extra: String = "") -> [String] {
    """
    @table
    \(cpu)
    MemTotal:        8000000 kB
    MemFree:          500000 kB
    MemAvailable:    6000000 kB
    Buffers:          100000 kB
    Cached:          5000000 kB
    SwapTotal:       2000000 kB
    SwapFree:        1500000 kB
    @flow
    0.52 0.31 0.12 2/345 6789
    \(uptime) 12345.67
    Inter-|   Receive                                                |  Transmit
     face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
        lo: 999999999       0    0    0    0     0          0         0 999999999       0    0    0    0     0       0          0
      eth0:\(eth0.0)       0    0    0    0     0          0         0 \(eth0.1)       0    0    0    0     0       0          0
    docker0: \(eth0.0 * 7)       0    0    0    0     0          0         0 \(eth0.1 * 7)       0    0    0    0     0       0          0
    \(extra)
    """.split(separator: "\n").map(String.init)
}

private let cards = "@cards\neth0"
private let before = "cpu  100 0 100 800 0 0 0 0 50 0\ncpu0 50 0 50 400 0 0 0 0\ncpu1 50 0 50 400 0 0 0 0"
private let after = "cpu  160 0 120 1000 10 0 0 10 90 0\ncpu0 150 0 50 400 0 0 0 0\ncpu1 60 0 50 490 0 0 0 0"

@Suite struct StatsTests {
    @Test func turnsCountersIntoRates() throws {
        var parser = StatsParser()
        let first = parser.read(sample(cpu: before, uptime: 100, eth0: (1000, 2000), extra: cards), at: .now)
        #expect(first == nil, "nothing to compare with yet")
        let second = parser.read(sample(cpu: after, uptime: 102, eth0: (5000, 3000)), at: .now), frame = try #require(second)
        #expect(abs(frame.cpu - 80.0 / 300) < 0.0001, "waiting for disks isn't work, stolen time isn't ours, and guest time is already in user time")
        #expect(frame.cores == [1, 0.1])
        #expect(frame.memory.used == 2_000_000 * 1024 && frame.memory.fraction == 0.25)
        #expect(frame.swap.fraction == 0.25)
        #expect(frame.load == [0.52, 0.31, 0.12])
        #expect(frame.download == 2000 && frame.upload == 500, "only real cards count, and the server's clock is used")
        #expect(frame.uptime == 102)
    }

    @Test func aRebootStartsAgain() {
        var parser = StatsParser()
        _ = parser.read(sample(cpu: after, uptime: 90000, eth0: (5000, 3000), extra: cards), at: .now)
        let atBoot = parser.read(sample(cpu: before, uptime: 20, eth0: (10, 10)), at: .now)
        let later = parser.read(sample(cpu: after, uptime: 22, eth0: (30, 10)), at: .now)
        #expect(atBoot == nil && later?.download == 10)
    }

    @Test func aCounterThatGoesBackIsntNegativeTraffic() {
        var parser = StatsParser()
        _ = parser.read(sample(cpu: after, uptime: 100, eth0: (5000, 3000), extra: cards), at: .now)
        let frame = parser.read(sample(cpu: before, uptime: 102, eth0: (10, 10)), at: .now)
        #expect(frame?.download == 0 && frame?.cpu == 0)
    }

    @Test func listsEachRealDiskOnce() throws {
        let table = """
        @mounts
        /dev/sda2 / ext4 rw 0 0
        /dev/sda1 /boot/efi vfat rw 0 0
        /dev/sdb1 /mnt/My\\040Photos ext4 rw 0 0
        /dev/sdb1 /srv/bind ext4 rw 0 0
        tank/media /tank/media zfs rw 0 0
        /dev/sda2 /etc/hosts ext4 rw 0 0
        @df
        Filesystem     1024-blocks      Used Available Capacity Mounted on
        udev               4000000         0   4000000       0% /dev
        tmpfs               800000      1000    799000       1% /run
        /dev/sda2        100000000  45000000  50000000      48% /
        /dev/sda1           500000      6000    494000       2% /boot/efi
        /dev/sdb1        900000000 855000000  45000000      95% /mnt/My Photos
        /dev/sdb1        900000000 855000000  45000000      95% /srv/bind
        tank/media       700000000 100000000 600000000      15% /tank/media
        """
        var parser = StatsParser()
        _ = parser.read(sample(cpu: before, uptime: 100, eth0: (0, 0), extra: table), at: .now)
        let frame = parser.read(sample(cpu: after, uptime: 102, eth0: (0, 0)), at: .now), disks = try #require(frame).disks
        #expect(disks.map(\.mount) == ["/", "/boot/efi", "/mnt/My Photos", "/tank/media"])
        #expect(abs(disks[0].space.fraction - 45.0 / 95) < 0.0001, "the same percentage as df, which leaves out what's reserved for root")
        #expect(disks[2].space.fraction == 0.95)
    }

    @Test func survivesNonsense() {
        var parser = StatsParser()
        for lines in [[], ["@table"], ["@flow", "x", "y"], ["@table", "cpu", "cpu 1", "cpu a b c d", "@flow", "nan nan nan", "inf 1", ":::", "x: 1"],
                      ["@table", "cpu 9 9 9 9 9 9 9 9", "Mem", "MemTotal: inf kB", "@flow", "", "1e400", "eth0: -5 0 0 0 0 0 0 0 -9"]] {
            for _ in 0..<2 {
                if let frame = parser.read(lines, at: .now) { #expect(frame.cpu.isFinite && frame.download.isFinite && frame.memory.fraction.isFinite) }
            }
        }
    }
}
