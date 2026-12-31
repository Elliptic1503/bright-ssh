import Foundation
import Testing
@testable import SSHineCore

@Suite struct ConcernTests {
    private let gigabyte = 1_073_741_824.0
    private let everything = Set(Concern.Kind.allCases)
    private func status(_ state: ServerState) -> ServerStatus { ServerStatus(state: state, evidence: "Because.", checkedAt: Date(timeIntervalSince1970: 100)) }
    private func disk(_ used: Double, of total: Double) -> StatsFrame.Disk { .init(mount: "/srv", space: .init(used: used * gigabyte, total: total * gigabyte)) }

    @Test func aHealthyServerHasNone() {
        #expect(Concern.all(status: status(.online), login: nil).isEmpty)
        #expect(Concern.all(status: status(.unknown), login: LoginReport(problem: .failed("later"))).isEmpty, "that sorts itself out")
    }

    @Test func offlineIsAllThatCanBeSaid() {
        let login = LoginReport(problem: .refused(login: "alice@web"))
        #expect(Concern.all(status: status(.offline), login: login, disk: DiskWarning([disk(99, of: 100)], seen: .now)).map(\.kind) == [.offline])
    }

    @Test func listsTheMostUrgentFirst() {
        let warning = DiskWarning([disk(10, of: 100), disk(95, of: 100)], seen: .now)
        let changed = Concern.all(status: status(.rebootNeeded), login: LoginReport(problem: .hostKeyChanged), disk: warning)
        #expect(changed.map(\.kind) == [.hostKeyChanged, .diskNearlyFull, .rebootNeeded])
        #expect(Concern.all(status: status(.online), login: LoginReport(problem: .tooManyKeys)).map(\.kind) == [.loginStopped])
    }

    @Test func onlyWarnsAboutFullDisks() {
        #expect(DiskWarning([disk(89, of: 100)], seen: .now) == nil)
        #expect(DiskWarning([], seen: .now) == nil)
        #expect(DiskWarning([disk(90, of: 100)], seen: .now)?.mount == "/srv")
    }

    @Test func givesBothNumbersInOneUnit() {
        let english = Locale(identifier: "en_GB")
        #expect(Amount(.init(used: 41 * gigabyte, total: 80 * gigabyte), locale: english).text == "41 of 80 GB")
        #expect(Amount(.init(used: 0.3 * gigabyte, total: 8 * gigabyte), locale: english).text == "0.3 of 8 GB")
        let big = Amount(.init(used: 14.1 * 1024 * gigabyte, total: 14.6 * 1024 * gigabyte), locale: english)
        #expect(big.left == "0.5" && big.total == "15 TB")
        #expect(Amount(.init(used: 0, total: 0), locale: english).text == "0 of 0 bytes")
        #expect(Amount(.init(used: 1024, total: 1024), locale: english).text == "1 of 1 KB")
    }

    @Test func remembersSinceWhen() {
        var log = ConcernLog()
        let offline = Concern(kind: .offline, reason: "", seen: Date(timeIntervalSince1970: 10)), later = Concern(kind: .offline, reason: "", seen: Date(timeIntervalSince1970: 99))
        log.note([offline], noticeable: everything, for: "web")
        log.note([later], noticeable: everything, for: "web")
        #expect(log.start(of: .offline, for: "web") == offline.seen)
        // The Mac lost its own connection. That doesn't mean the server is back.
        log.note([], noticeable: [], for: "web")
        log.note([later], noticeable: everything, for: "web")
        #expect(log.start(of: .offline, for: "web") == offline.seen)
        log.note([], noticeable: everything, for: "web")
        #expect(log.start(of: .offline, for: "web") == nil && log == ConcernLog())
    }

    @Test func knowsWhatItCannotSee() {
        let tried = LoginReport(problem: .failed("later"), attemptedAt: .now), worked = LoginReport(system: nil, loggedInAt: .now, attemptedAt: .now)
        #expect(Concern.noticeable(status: status(.offline), login: worked, checksLogins: true) == [.offline])
        #expect(Concern.noticeable(status: status(.unknown), login: nil, checksLogins: true) == [.diskNearlyFull])
        #expect(!Concern.noticeable(status: status(.online), login: nil, checksLogins: true).contains(.rebootNeeded), "the first check isn't done")
        #expect(!Concern.noticeable(status: status(.online), login: tried, checksLogins: true).contains(.rebootNeeded))
        #expect(Concern.noticeable(status: status(.online), login: worked, checksLogins: true) == everything)
        #expect(Concern.noticeable(status: status(.online), login: nil, checksLogins: false) == everything)
    }

    @Test func survivesASave() throws {
        let folder = try TemporaryFolder(), store = StateStore(folder: folder.path)
        var state = SavedState()
        state.pin("web"); state.pin("db", before: "web")
        state.opened("db", at: Date(timeIntervalSince1970: 1)); state.opened("web", at: Date(timeIntervalSince1970: 2)); state.opened("db", at: Date(timeIntervalSince1970: 3))
        state.concerns.note([.init(kind: .rebootNeeded, reason: "", seen: Date(timeIntervalSince1970: 5))], noticeable: everything, for: "web")
        state.fullDisks["web"] = DiskWarning([disk(95, of: 100)], seen: Date(timeIntervalSince1970: 6))
        try store.save(state)
        #expect(store.load() == state)
        #expect(state.recent.map(\.server) == ["db", "web"])
        state.rename("web", to: "www")
        #expect(state.pinned == ["db", "www"] && state.recent.last?.server == "www" && state.fullDisks["www"] != nil)
        #expect(state.concerns.start(of: .rebootNeeded, for: "www") != nil)
    }
}
