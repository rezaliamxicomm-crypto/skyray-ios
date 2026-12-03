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

    private typealias Row = (Int64, Int64, Int64)   // up, down, answered — as the tunnel would give them, a second apart
    private func run(_ rows: [Row]) -> [AutoPolicy.StallSample] {
        rows.enumerated().map { AutoPolicy.StallSample(at: 1000 + Double($0.offset), up: $0.element.0, down: $0.element.1, answered: $0.element.2) }
    }
    /// The rule itself is tested with the alarm switched on — since 4.0.0 it ships off and the box turns it on; `armed` false asks the policy as it is.
    private func stalled(_ rows: [Row], _ policy: AutoPolicy = AutoPolicy(), armed: Bool = true) -> Bool {
        let s = run(rows)
        var asked = policy
        if armed { asked.alarmOn = 1 }
        return asked.stalled(s, now: s.last?.at ?? 0)
    }
    private var on: AutoPolicy { var armed = AutoPolicy(); armed.alarmOn = 1; return armed }
    private func times(_ n: Int, _ row: Row) -> [Row] { Array(repeating: row, count: n) }
    private let quiet: Row = (5000, 9000, 5000)        // 5000 sent and answered
    private let waiting: Row = (8000, 9000, 5000)      // 3000 more gone out, nothing back

    func testAStallIsBytesThatHaveWaitedTheWholeWindowForAnAnswer() {
        // stallSec is 4; what 3 kB need to leave the phone is less than the sampling's own second, and is not charged
        XCTAssertFalse(stalled([quiet] + times(4, waiting)))            // three seconds: not yet
        XCTAssertTrue(stalled([quiet] + times(5, waiting)))
        let answeredLate: Row = (8000, 9001, 8000)
        XCTAssertFalse(stalled([quiet] + times(5, waiting) + [answeredLate]))     // one byte back and the waiting is over
        let little: Row = (6500, 9000, 5000)
        XCTAssertFalse(stalled([quiet] + times(12, little)))            // too little waiting, however long
        XCTAssertFalse(stalled([waiting])); XCTAssertFalse(on.stalled([], now: 1000))
    }

    func testABurstAfterAQuietSpellIsNoStall() {
        // the fault of every version before: quiet for five seconds, then a tap sends 6000 bytes — the sample a moment later, before
        // the first byte back, read "6000 up and none down over the window"
        let burst: Row = (11000, 9000, 5000)
        XCTAssertFalse(stalled(times(5, quiet) + [burst]))
        XCTAssertFalse(stalled(times(5, quiet) + times(4, burst)))
        XCTAssertTrue(stalled(times(5, quiet) + times(5, burst)))       // …only when the burst itself has waited the window
    }

    func testARequestRightAfterTheLastByteBackCountsFromThatByte() {
        // the line dies; a request goes out a moment after the last byte came back, inside the same second: the tunnel says what
        // has gone out since that byte, so nothing depends on when the sample fell
        let before: Row = (5000, 9000, 4800)
        let cut: Row = (8200, 9300, 5000)
        XCTAssertEqual(run([before, cut]).last?.waiting, 3200)
        XCTAssertFalse(stalled([before] + times(4, cut)))
        XCTAssertTrue(stalled([before] + times(5, cut)))
    }

    func testWhatThePhoneStillHoldsGetsTheTimeItNeedsToLeave() {
        // a photo of 300 kB: the phone's buffers take all of it in a tenth of a second, the far end has it seconds later. Measured so
        // on a loopback probe (sender, relay, a sink at 50 kB/s): all handed over at once, delivered after 6.0 s
        let photo: Row = (5000 + 307_200, 9000, 5000)
        let answered: Row = (312_200, 9600, 312_200)
        XCTAssertFalse(stalled([quiet] + times(7, photo)))                          // the rule of the round before alarmed here
        XCTAssertFalse(stalled([quiet] + times(7, photo) + times(30, answered)))    // answered at seven seconds: nothing
        XCTAssertFalse(stalled([quiet] + times(22, photo)))                         // 4 s and the 18.75 s its bytes need at 128 kbit/s, less the tick
        XCTAssertTrue(stalled([quiet] + times(23, photo)))                          // …a line that has died is found then
        let stuck: Row = (405_000, 9000, 5000)                                      // 400 kB taken at once, then nothing leaves and nothing comes
        XCTAssertFalse(stalled([quiet] + times(28, stuck))); XCTAssertTrue(stalled([quiet] + times(29, stuck)))
    }

    func testAnUploadInFlightIsNoStallHoweverLongItsFarEndSaysNothing() {
        // paced by the wire, 60 kB a second, nothing back: what waits grows faster than the clock, and past what the buffers can hold
        // every further hand-over is the line taking bytes
        let flying: [Row] = (0..<61).map { (Int64(5000 + 60_000 * $0), Int64(9000), Int64(5000)) }
        for n in 2...61 { XCTAssertFalse(stalled(Array(flying.prefix(n))), "at \(n) samples") }
        // …then nothing more leaves and nothing comes: the buffers' two megabytes get their 128 s less the tick, and four more
        XCTAssertFalse(stalled(flying + times(130, flying[60])))
        XCTAssertTrue(stalled(flying + times(131, flying[60])))
        // answers on the way (a window update every fourth second) clear the waiting, not the buffers: what was handed over
        // in the last ten seconds still counts as held
        var up: Int64 = 5000, down: Int64 = 9000, answered: Int64 = 5000
        var withAnswers: [Row] = []
        for i in 0..<60 {
            up += 30_000
            if i % 4 == 3 { down += 40; answered = up }
            withAnswers.append((up, down, answered))
        }
        for n in 2...60 { XCTAssertFalse(stalled(Array(withAnswers.prefix(n))), "at \(n) samples") }
    }

    func testRetriesDoNotHideADeadLine() {
        // knocks of 1 kB a second, nothing back: 2 kB (2,048 B) wait from the fourth sample on
        let knocks: [Row] = (0..<12).map { (Int64(5000 + 1000 * $0), Int64(9000), Int64(5000)) }
        XCTAssertFalse(stalled(Array(knocks.prefix(7)))); XCTAssertTrue(stalled(Array(knocks.prefix(8))))
        // a storm of 6 kB a second, which read as an upload to the rule of the round before for as long as it lasted
        let storm: [Row] = (0..<40).map { (Int64(5000 + 6000 * $0), Int64(9000), Int64(5000)) }
        XCTAssertFalse(stalled(Array(storm.prefix(7)))); XCTAssertTrue(stalled(Array(storm.prefix(8))))
    }

    func testACutAfterAnAnsweredPhotoIsFoundAsSoon() {
        // the photo handed over and answered; twelve seconds after it went, 3 kB that the line never answers
        let handed: Row = (312_200, 9000, 5000), answered: Row = (312_200, 9600, 312_200), asked: Row = (315_200, 9600, 312_200)
        let rows = [quiet] + times(6, handed) + times(6, answered) + times(8, asked)
        XCTAssertFalse(stalled(Array(rows.prefix(17)))); XCTAssertTrue(stalled(Array(rows.prefix(18))))   // the requests are the fourteenth sample
    }

    func testTheBoxCanTakeBackEachOfThisVersionsRules() {
        // 4.0.0: the line-keeping rules ship on, and the box can take each back by itself (`calm`, a sum: 1 the judge, 2 the second look, 4 the lines that wait)
        // 4.0.2: more — 8 a failed test asked again while the phone's own bytes pass, 16 a line in use that answers stays (32 is Android's)
        let d = AutoPolicy.default
        XCTAssertEqual(d.calm, 63); XCTAssertTrue(d.judgeSlow); XCTAssertTrue(d.lookTwice); XCTAssertTrue(d.linesWait)
        XCTAssertTrue(d.askAgain); XCTAssertTrue(d.answeringStays)
        let off = AutoPolicy.parse("calm=0")
        XCTAssertFalse(off.judgeSlow); XCTAssertFalse(off.lookTwice); XCTAssertFalse(off.linesWait)
        XCTAssertFalse(off.askAgain); XCTAssertFalse(off.answeringStays)
        // the box of the day 4.0.2 was built knows the key up to 7: `calm=7` is 4.0.0's own default, and takes 4.0.2's rules back together
        let as400 = AutoPolicy.parse("calm=7")
        XCTAssertTrue(as400.judgeSlow); XCTAssertTrue(as400.lookTwice); XCTAssertTrue(as400.linesWait)
        XCTAssertFalse(as400.askAgain); XCTAssertFalse(as400.answeringStays)
        XCTAssertTrue(AutoPolicy.parse("calm=15").askAgain); XCTAssertFalse(AutoPolicy.parse("calm=15").answeringStays)
        XCTAssertTrue(AutoPolicy.parse("calm=23").answeringStays); XCTAssertFalse(AutoPolicy.parse("calm=23").askAgain)
        let noWait = AutoPolicy.parse("calm=3")
        XCTAssertTrue(noWait.judgeSlow); XCTAssertTrue(noWait.lookTwice); XCTAssertFalse(noWait.linesWait)
        let onlyWait = AutoPolicy.parse("calm=4")
        XCTAssertFalse(onlyWait.judgeSlow); XCTAssertFalse(onlyWait.lookTwice); XCTAssertTrue(onlyWait.linesWait)
        XCTAssertTrue(AutoPolicy.parse("calm=2").lookTwice); XCTAssertFalse(AutoPolicy.parse("calm=2").judgeSlow)
        XCTAssertEqual(AutoPolicy.parse("calm=99").calm, 63); XCTAssertEqual(AutoPolicy.parse("calm=-3").calm, 0); XCTAssertEqual(AutoPolicy.parse("calm=x").calm, 63)
        // the row the box sends today names no `calm`: everything is in force
        XCTAssertEqual(AutoPolicy.parse("search=15,sfetch=60,stall=3,timeout=4,stallon=0").calm, 63)
    }

    func testTheBoxCanQuietTheDetectorOfThisVersion() {
        let rows = [quiet] + times(5, waiting)
        // 4.0.0: the alarm ships OFF and the box turns it on (`alarm=1`), for this version alone
        XCTAssertEqual(AutoPolicy.default.alarmOn, 0)
        XCTAssertTrue(stalled(rows))                                                            // the rows are a stall by the rule…
        XCTAssertFalse(stalled(rows, .default, armed: false))                                   // …and the policy as it ships never fires
        XCTAssertFalse(stalled(rows, AutoPolicy.parse("alarm=0"), armed: false))
        XCTAssertTrue(stalled(rows, AutoPolicy.parse("alarm=1"), armed: false))
        XCTAssertEqual(AutoPolicy.parse("alarm=9").alarmOn, 1); XCTAssertEqual(AutoPolicy.parse("alarm=-4").alarmOn, 0)
        XCTAssertEqual(AutoPolicy.parse("alarm=x").alarmOn, 0)
        // `stallon` is the key of 3.1.1 and 3.1.2, which the box holds at 0 (their alarm cost customers their line): this version
        // does not read it — neither value of it moves this version's alarm, the row the box sends today leaves it off, and
        // `alarm` alone turns it on
        XCTAssertFalse(stalled(rows, AutoPolicy.parse("stallon=1"), armed: false))
        XCTAssertFalse(stalled(rows, AutoPolicy.parse("search=15,sfetch=60,stall=3,timeout=4,stallon=0"), armed: false))
        XCTAssertTrue(stalled(rows, AutoPolicy.parse("search=15,sfetch=60,stall=3,timeout=4,stallon=0,alarm=1"), armed: false))
        XCTAssertFalse(stalled(rows, AutoPolicy.parse("stallon=1,alarm=0"), armed: false))
        XCTAssertFalse(stalled(rows, AutoPolicy.parse("stall=10")))     // the window follows the header's `stall`, as before
        XCTAssertTrue(stalled([quiet] + times(4, waiting), AutoPolicy.parse("stall=3")))
        XCTAssertFalse(stalled([quiet] + times(3, waiting), AutoPolicy.parse("stall=3")))
    }

    func testTheBoxCanMoveTheSlowestUplinkReckonedWith() {
        // a 300 kB photo handed to a line that has died: found after 4 s and the time its bytes would need
        let photo: Row = (5000 + 307_200, 9000, 5000)
        XCTAssertEqual(AutoPolicy.default.stallRateKb, 16)
        XCTAssertFalse(stalled([quiet] + times(22, photo))); XCTAssertTrue(stalled([quiet] + times(23, photo)))                  // 18.75 s at 16 kB/s
        let faster = AutoPolicy.parse("stallrate=32")                                                                             // 9.4 s at 32 kB/s
        XCTAssertFalse(stalled([quiet] + times(13, photo), faster)); XCTAssertTrue(stalled([quiet] + times(14, photo), faster))
        let slower = AutoPolicy.parse("stallrate=8")                                                                              // 37.5 s at 8 kB/s
        XCTAssertFalse(stalled([quiet] + times(41, photo), slower)); XCTAssertTrue(stalled([quiet] + times(42, photo), slower))
        // …and whatever the box says, what the phone holds never gets more than three minutes: two megabytes at 4 kB/s would be nine
        let twoMb: Row = (5000 + 2 * 1024 * 1024, 9000, 5000)
        let slowest = AutoPolicy.parse("stallrate=4")
        XCTAssertFalse(stalled([quiet] + times(184, twoMb), slowest)); XCTAssertTrue(stalled([quiet] + times(185, twoMb), slowest))
        // the engine keeps enough samples for the longest wait there can be: the longest `stall`, the ceiling, the look-back
        XCTAssertGreaterThanOrEqual(Double(AutoPolicy.stallSamples), 60 + AutoPolicy.stallDrainMax + AutoPolicy.stallLately + 2)
        XCTAssertEqual(AutoPolicy.parse("stallrate=1").stallRateKb, 4); XCTAssertEqual(AutoPolicy.parse("stallrate=99999").stallRateKb, 1024)
        XCTAssertEqual(AutoPolicy.parse("stallrate=x").stallRateKb, 16)
    }

    func testWhatWaitedIsForgivenWhereTheEngineSaysSo() {
        // a verdict, a change of line, a search's end: the engine marks everything sent so far as answered; the same bytes do not
        // raise the alarm again
        let forgiven = run([quiet] + times(6, waiting)).map { $0.forgiven }
        XCTAssertFalse(on.stalled(forgiven, now: forgiven.last?.at ?? 0))
        // a reading torn between two counters never counts below nothing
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
