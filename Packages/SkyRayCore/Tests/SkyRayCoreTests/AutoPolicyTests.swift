import XCTest
@testable import SkyRayCore

final class AutoPolicyTests: XCTestCase {
    private let p = AutoPolicy()
    private func c(_ id: String, _ delay: Int64, _ order: Int) -> AutoSelect.Candidate { AutoSelect.Candidate(id: id, delayMs: delay, order: order) }

    func testThePullKeysAreParsedAndClamped() {
        let q = AutoPolicy.parse("pull=96,pullcap=100,pullwin=3")
        XCTAssertEqual(q.pullKb, 96); XCTAssertEqual(q.pullCapPerHour, 60); XCTAssertEqual(q.pullWinSec, 5)
        XCTAssertEqual(AutoPolicy.parse("pull=0").pullKb, 0)
        XCTAssertEqual(AutoPolicy.parse("pull=999").pullKb, 256)
        XCTAssertEqual(AutoPolicy.default.pullKb, 128); XCTAssertEqual(AutoPolicy.default.pullCapPerHour, 6); XCTAssertEqual(AutoPolicy.default.pullWinSec, 15)
    }

    func testTheMarginIsAShareOfTheLineInUseWithAFloor() {
        XCTAssertTrue(p.shouldSwitch(currentMs: 400, bestMs: 330))      // 60 ms margin at 400
        XCTAssertFalse(p.shouldSwitch(currentMs: 400, bestMs: 345))
        XCTAssertTrue(p.shouldSwitch(currentMs: 100, bestMs: 70))       // the 25 ms floor applies under 167 ms
        XCTAssertFalse(p.shouldSwitch(currentMs: 100, bestMs: 80))
        XCTAssertFalse(p.shouldSwitch(currentMs: 200, bestMs: 200))
    }

    func testAFailedLineInUseIsLeftAtOnceAndAnUnmeasuredOneWaits() {
        XCTAssertTrue(p.shouldSwitch(currentMs: -1, bestMs: 900))
        XCTAssertFalse(p.shouldSwitch(currentMs: 0, bestMs: 50))
        XCTAssertFalse(p.shouldSwitch(currentMs: -1, bestMs: -1))
        XCTAssertFalse(p.shouldSwitch(currentMs: 300, bestMs: 0))
    }

    func testTheTargetIsTheBestLineOnlyWhenItEarnsTheMove() {
        let lines = [c("relay", 180, 0), c("clean1", 160, 1), c("clean2", -1, 2), c("ws", 0, 3)]
        XCTAssertNil(p.target(current: "relay", candidates: lines, pinned: false))        // 160 is not 27 (15 % of 180) under 180
        XCTAssertEqual(p.target(current: "relay", candidates: [c("relay", 180, 0), c("clean1", 150, 1)], pinned: false), "clean1")   // 150 is
        XCTAssertEqual(p.target(current: "clean2", candidates: lines, pinned: false), "clean1")
        XCTAssertEqual(p.target(current: nil, candidates: lines, pinned: false), "clean1")
        XCTAssertEqual(p.target(current: "gone", candidates: lines, pinned: false), "clean1")
        XCTAssertNil(p.target(current: "ws", candidates: lines, pinned: false))
        XCTAssertNil(p.target(current: "clean2", candidates: lines, pinned: true))
        XCTAssertNil(p.target(current: "relay", candidates: [c("relay", -1, 0), c("x", -1, 1)], pinned: false))
        XCTAssertNil(p.target(current: "clean1", candidates: lines, pinned: false))
    }

    /// Samples a second apart: each (up, down, answered) as the tunnel would give them.
    private func run(_ s: [(Int64, Int64, Int64)]) -> [AutoPolicy.StallSample] {
        s.enumerated().map { AutoPolicy.StallSample(at: 1000 + Double($0.offset), up: $0.element.0, down: $0.element.1, answered: $0.element.2) }
    }
    private func now(_ s: [AutoPolicy.StallSample]) -> Double { s.last?.at ?? 0 }

    func testAStallIsBytesThatHaveWaitedTheWholeWindowForAnAnswer() {
        // 5000 sent and answered; then 3000 more go out and nothing comes back (stallSec is 4)
        let quiet: (Int64, Int64, Int64) = (5000, 9000, 5000)
        let waiting: (Int64, Int64, Int64) = (8000, 9000, 5000)
        let s = run([quiet, waiting, waiting, waiting, waiting, waiting])
        XCTAssertTrue(p.stalled(s, now: now(s)))                               // they have waited four seconds
        XCTAssertFalse(p.stalled(Array(s.dropLast()), now: now(s) - 1))        // three seconds: not yet
        let answeredLate = run([quiet, waiting, waiting, waiting, waiting, (8000, 9001, 8000)])
        XCTAssertFalse(p.stalled(answeredLate, now: now(answeredLate)))        // one byte back and the waiting is over
        let little: (Int64, Int64, Int64) = (6500, 9000, 5000)
        let t = run([quiet, little, little, little, little, little])
        XCTAssertFalse(p.stalled(t, now: now(t)))                              // too little waiting
        XCTAssertFalse(p.stalled(run([waiting]), now: 1000)); XCTAssertFalse(p.stalled([], now: 1000))
    }

    func testABurstAfterAQuietSpellIsNoStall() {
        // the fault of every version before: quiet for five seconds, then a tap sends 6000 bytes — the sample a moment later, before
        // the first byte back, read "6000 up and none down over the window"
        let quiet: (Int64, Int64, Int64) = (5000, 9000, 5000)
        let burst: (Int64, Int64, Int64) = (11000, 9000, 5000)
        let s = run([quiet, quiet, quiet, quiet, quiet, burst])
        XCTAssertFalse(p.stalled(s, now: now(s)))
        let later = run([quiet, quiet, quiet, quiet, quiet, burst, burst, burst, burst])
        XCTAssertFalse(p.stalled(later, now: now(later)))
        let waited = run([quiet, quiet, quiet, quiet, quiet, burst, burst, burst, burst, burst])
        XCTAssertTrue(p.stalled(waited, now: now(waited)))                     // …only when the burst itself has waited the window
    }

    func testARequestRightAfterTheLastByteBackCountsFromThatByte() {
        // the line dies; a request goes out a moment after the last byte came back, inside the same second: the tunnel says what
        // has gone out since that byte, so nothing depends on when the sample fell
        let before: (Int64, Int64, Int64) = (5000, 9000, 4800)
        let cut: (Int64, Int64, Int64) = (8200, 9300, 5000)
        let s = run([before, cut, cut, cut, cut, cut])
        XCTAssertEqual(s.last?.waiting, 3200)
        XCTAssertTrue(p.stalled(s, now: now(s)))
    }

    func testAnUploadInFlightIsNoStallAndOneThatStopsIs() {
        // an upload over a line that carries: 60 kB leave every second, the server says nothing until the end
        let flyingRows: [(Int64, Int64, Int64)] = (0..<8).map { (Int64(5000 + $0 * 60_000), Int64(9000), Int64(5000)) }
        let flying = run(flyingRows)
        XCTAssertFalse(p.stalled(flying, now: now(flying)))
        // the same upload onto a line that has died: the core's buffers take 400 kB at once, then nothing more leaves
        let first: (Int64, Int64, Int64) = (5000, 9000, 5000)
        let full: (Int64, Int64, Int64) = (405_000, 9000, 5000)
        let stuck = run([first, full, full, full, full, full, full])
        XCTAssertTrue(p.stalled(stuck, now: now(stuck)))
        // a trickle of retries is no upload: 1 kB a second, nothing back
        let knockingRows: [(Int64, Int64, Int64)] = (0..<9).map { (Int64(5000 + $0 * 1000), Int64(9000), Int64(5000)) }
        let knocking = run(knockingRows)
        XCTAssertTrue(p.stalled(knocking, now: now(knocking)))
    }

    func testTheBoxCanQuietTheDetectorOfThisVersion() {
        let quiet: (Int64, Int64, Int64) = (5000, 9000, 5000)
        let waiting: (Int64, Int64, Int64) = (8000, 9000, 5000)
        let s = run([quiet, waiting, waiting, waiting, waiting, waiting])
        XCTAssertEqual(AutoPolicy.default.stallOn, 1)
        XCTAssertTrue(AutoPolicy.default.stalled(s, now: now(s)))
        XCTAssertFalse(AutoPolicy.parse("stallon=0").stalled(s, now: now(s)))
        XCTAssertTrue(AutoPolicy.parse("stallon=1").stalled(s, now: now(s)))
        XCTAssertEqual(AutoPolicy.parse("stallon=9").stallOn, 1); XCTAssertEqual(AutoPolicy.parse("stallon=-4").stallOn, 0)
        XCTAssertEqual(AutoPolicy.parse("stallon=x").stallOn, 1)
        XCTAssertFalse(AutoPolicy.parse("stall=10").stalled(s, now: now(s)))   // the window follows the header's `stall`, as before
        XCTAssertTrue(AutoPolicy.parse("stall=3").stalled(Array(s.dropLast()), now: now(s) - 1))
    }

    func testAReadingTornBetweenTwoCountersNeverCountsBelowNothing() {
        // the counters are read one after the other while the tunnel runs: `answered` may be a moment newer than `up`
        XCTAssertEqual(AutoPolicy.StallSample(at: 0, up: 5000, down: 9000, answered: 5200).waiting, 0)
    }

    func testTheHeaderReplacesValuesWithinBoundsAndIgnoresTheRest() {
        let q = AutoPolicy.parse("round=120, failed=600;idle=300,margin=10,floor=40,stall=6,timeout=4,conc=16,fresh=900,colour=blue,round=x")
        XCTAssertEqual(q, AutoPolicy(roundSec: 120, failedRetrySec: 600, idleSec: 300, marginPct: 10, floorMs: 40, stallSec: 6, probeTimeoutSec: 4, concurrency: 16, freshSec: 900))
        XCTAssertEqual(AutoPolicy.parse(nil), AutoPolicy())
        XCTAssertEqual(AutoPolicy.parse(" "), AutoPolicy())
        XCTAssertEqual(AutoPolicy.parse("garbage"), AutoPolicy())
        XCTAssertEqual(AutoPolicy.parse("round=5,failed=1,idle=1,margin=200,floor=-3,stall=1,timeout=0,conc=0,fresh=-1"),
                       AutoPolicy(roundSec: 30, failedRetrySec: 30, idleSec: 60, marginPct: 90, floorMs: 0, stallSec: 3, probeTimeoutSec: 2, concurrency: 1, freshSec: 0))
        XCTAssertEqual(AutoPolicy.parse("margin=30", base: q).marginPct, 30)
        XCTAssertEqual(AutoPolicy.parse("margin=30", base: q).roundSec, 120)
    }

    func testTheSearchingCadenceComesFromTheHeaderToo() {
        XCTAssertEqual(AutoPolicy().searchSec, 60)
        XCTAssertEqual(AutoPolicy().searchFetchSec, 300)
        let q = AutoPolicy.parse("search=30,sfetch=120")
        XCTAssertEqual(q.searchSec, 30)
        XCTAssertEqual(q.searchFetchSec, 120)
        let clamped = AutoPolicy.parse("search=1,sfetch=99999")
        XCTAssertEqual(clamped.searchSec, 15)
        XCTAssertEqual(clamped.searchFetchSec, 3600)
    }

    func testTheTrickleKnobsComeFromTheHeaderToo() {
        let d = AutoPolicy()
        XCTAssertEqual(d.firstPaceSec, 1); XCTAssertEqual(d.currentSec, 30); XCTAssertEqual(d.jitterPct, 10)
        XCTAssertEqual(d.dwellSec, 90); XCTAssertEqual(d.persistPasses, 2); XCTAssertEqual(d.retryCapSec, 7200)
        let q = AutoPolicy.parse("pace=5,cur=60,jitter=50,dwell=300,persist=3,cap=600")
        XCTAssertEqual(q.firstPaceSec, 5); XCTAssertEqual(q.currentSec, 60); XCTAssertEqual(q.jitterPct, 50)
        XCTAssertEqual(q.dwellSec, 300); XCTAssertEqual(q.persistPasses, 3); XCTAssertEqual(q.retryCapSec, 600)
        let clamped = AutoPolicy.parse("pace=0,cur=9999,jitter=99,dwell=-5,persist=0,cap=1")
        XCTAssertEqual(clamped.firstPaceSec, 1); XCTAssertEqual(clamped.currentSec, 300); XCTAssertEqual(clamped.jitterPct, 50)
        XCTAssertEqual(clamped.dwellSec, 0); XCTAssertEqual(clamped.persistPasses, 1); XCTAssertEqual(clamped.retryCapSec, 60)
        // twice the margin: 15 % and 25 ms become 30 % and 50 ms
        XCTAssertTrue(d.shouldSwitch(currentMs: 400, bestMs: 270, factor: 2))    // 400 − 120 = 280: 270 is clearly better
        XCTAssertFalse(d.shouldSwitch(currentMs: 400, bestMs: 290, factor: 2))
        XCTAssertTrue(d.shouldSwitch(currentMs: 400, bestMs: 290))                // by the plain margin it is
    }
}
