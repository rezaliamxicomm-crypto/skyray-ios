import XCTest
@testable import SkyRayCore

/// The rules of a fetch's race (FetchRace): the first fresh signed answer wins at once; everything else waits for the last way.
final class FetchRaceTests: XCTestCase {
    private let now: Int64 = 1_800_000_000

    private func answer(_ status: Int, signedAgo: Int64? = 5, signed: String = "ok") -> EchFetchResult {
        var r = EchFetchResult()
        r.status = status; r.echAccepted = true; r.signed = signed
        r.signedAt = signedAgo.map { now - $0 } ?? 0
        return r
    }

    /// A race over `ways` ways, with what it decided (nil until it has) and how often.
    private func race(_ ways: Int, held: Int64? = nil) -> (FetchRace<String>, () -> (decided: Int, way: String?, status: Int?)) {
        var count = 0; var way: String?; var status: Int?
        let r = FetchRace<String>(ways: ways, heldSignedAt: held, now: now) { d in count += 1; way = d?.way; status = d?.result.status }
        return (r, { (count, way, status) })
    }

    func testTheFirstFreshSignedAnswerWinsAtOnceWhileTheOtherWaysStillRun() {
        guard !Etha.signKeys.isEmpty else { return }
        let (r, seen) = race(3)
        XCTAssertFalse(r.decided)
        XCTAssertEqual(r.take("hop", answer(200), answered: true), .winner)
        XCTAssertTrue(r.decided)
        XCTAssertEqual(seen().decided, 1); XCTAssertEqual(seen().way, "hop")           // decided with two ways still out: nobody waits for them
        XCTAssertEqual(r.take("ech", answer(200), answered: true), .late)              // a later answer, however good, changes nothing
        XCTAssertEqual(r.take("tunnel", nil, answered: false), .late)
        XCTAssertEqual(seen().decided, 1)                                              // the decision is handed out once
    }

    func testASignedRefusalIsTheBoxsWordToo() {
        guard !Etha.signKeys.isEmpty else { return }
        let (r, seen) = race(2)
        XCTAssertEqual(r.take("ech", answer(403), answered: true), .winner)
        XCTAssertEqual(seen().status, 403)
    }

    func testAnUnsignedStatusIsKeptAsideAndUsedOnlyWhenNothingSignedComes() {
        guard !Etha.signKeys.isEmpty else { return }
        var (r, seen) = race(3)
        XCTAssertEqual(r.take("hop", answer(404, signedAgo: nil, signed: "none"), answered: true), .other)
        XCTAssertFalse(r.decided)                                                      // a hop answering 404 fast does not end the race
        XCTAssertEqual(r.take("ech", answer(200), answered: true), .winner)
        XCTAssertEqual(seen().way, "ech")
        (r, seen) = race(2)
        XCTAssertEqual(r.take("hop", answer(404, signedAgo: nil, signed: "none"), answered: true), .other)
        XCTAssertEqual(r.take("ech", nil, answered: false), .nothing)
        XCTAssertEqual(seen().decided, 1); XCTAssertEqual(seen().status, 404)          // every way has ended: the status kept aside is all there is
    }

    func testAnAnswerSignedBeforeTheOneHeldOrTooLongAgoIsNeverTaken() {
        guard !Etha.signKeys.isEmpty else { return }
        let (r, seen) = race(3, held: now - 100)
        XCTAssertEqual(r.take("hop", answer(200, signedAgo: 500), answered: true), .older)                       // a replay of an answer older than the one held
        XCTAssertEqual(r.take("ech", answer(200, signedAgo: Etha.signedMaxAge + 10), answered: true), .older)   // (also older than the one held)
        XCTAssertEqual(r.take("tunnel", nil, answered: false), .nothing)
        XCTAssertEqual(seen().decided, 1); XCTAssertNil(seen().way)                    // nothing to take: the caller goes to its last resort
        let (r2, seen2) = race(1)
        XCTAssertEqual(r2.take("hop", answer(200, signedAgo: Etha.signedMaxAge + 10), answered: true), .tooOld)
        XCTAssertEqual(seen2().decided, 1); XCTAssertNil(seen2().way)
    }

    func testAStaleAnswerWaitsForAFresherOneAndTheFreshestStaleIsTakenWhenNoneComes() {
        guard !Etha.signKeys.isEmpty else { return }
        var (r, seen) = race(3)
        XCTAssertEqual(r.take("hop", answer(200, signedAgo: Etha.signedStaleAfter + 500), answered: true), .stale)
        XCTAssertFalse(r.decided)
        XCTAssertEqual(r.take("ech", answer(200), answered: true), .winner)
        XCTAssertEqual(seen().way, "ech")
        (r, seen) = race(3)
        XCTAssertEqual(r.take("hop1", answer(200, signedAgo: Etha.signedStaleAfter + 900), answered: true), .stale)
        XCTAssertEqual(r.take("hop2", answer(200, signedAgo: Etha.signedStaleAfter + 100), answered: true), .stale)
        XCTAssertEqual(r.take("ech", nil, answered: false), .nothing)
        XCTAssertEqual(seen().way, "hop2")                                             // the freshest of the stale ones, before any unsigned status
    }

    func testNothingFromAnyWayAndNoWayAtAll() {
        let (r, seen) = race(2)
        XCTAssertEqual(r.take("ech", nil, answered: false), .nothing)
        XCTAssertFalse(r.decided)
        var failed = EchFetchResult(); failed.error = "ech: no key"
        XCTAssertEqual(r.take("hop", failed, answered: false), .nothing)
        XCTAssertEqual(seen().decided, 1); XCTAssertNil(seen().way)
        let (r0, seen0) = race(0)
        XCTAssertTrue(r0.decided); XCTAssertEqual(seen0().decided, 1); XCTAssertNil(seen0().way)
    }

    func testAnswersFromManyThreadsDecideOnce() {
        guard !Etha.signKeys.isEmpty else { return }
        for _ in 0..<50 {
            let lock = NSLock(); var count = 0
            let r = FetchRace<Int>(ways: 8, heldSignedAt: nil, now: now) { _ in lock.lock(); count += 1; lock.unlock() }
            DispatchQueue.concurrentPerform(iterations: 8) { i in r.take(i, i % 2 == 0 ? self.answer(200) : nil, answered: i % 2 == 0) }
            XCTAssertEqual(count, 1)
        }
    }
}
