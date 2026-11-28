import XCTest
@testable import SkyRayCore

final class SearchFetchTests: XCTestCase {
    let box = AutoPolicy.parse("search=15,sfetch=60")   // what the box sends

    func testTheFirstCallIsDueAtOnceAndAnUnansweredOneIsTriedAgainAfter5Then10ThenEvery20Seconds() {
        var f = SearchFetch(); f.began(now: 1)
        XCTAssertTrue(f.due(now: 1))
        f.started(now: 1, policy: box); XCTAssertFalse(f.due(now: 1.5))                    // nothing else while the call is out
        f.done(now: 3, answered: false, policy: box); XCTAssertFalse(f.due(now: 7.9)); XCTAssertTrue(f.due(now: 8))
        f.started(now: 8, policy: box); f.done(now: 9, answered: false, policy: box); XCTAssertFalse(f.due(now: 18.9)); XCTAssertTrue(f.due(now: 19))
        f.started(now: 19, policy: box); f.done(now: 20, answered: false, policy: box); XCTAssertFalse(f.due(now: 39.9)); XCTAssertTrue(f.due(now: 40))
        f.started(now: 40, policy: box); f.done(now: 41, answered: false, policy: box); XCTAssertFalse(f.due(now: 60.9)); XCTAssertTrue(f.due(now: 61))
        XCTAssertEqual(f.failures, 4)
    }

    func testAnAnsweredCallThatBroughtNothingIsRepeatedOnceAfter20SecondsThenEverySearchFetchSec() {
        var f = SearchFetch(); f.began(now: 0); f.started(now: 0, policy: box)
        f.done(now: 1, answered: true, policy: box); XCTAssertFalse(f.due(now: 20.9)); XCTAssertTrue(f.due(now: 21))     // the box gives a phone still searching more lines then
        f.started(now: 21, policy: box); f.done(now: 22, answered: true, policy: box); XCTAssertFalse(f.due(now: 81.9)); XCTAssertTrue(f.due(now: 82))
        f.started(now: 82, policy: box); f.done(now: 83, answered: false, policy: box); XCTAssertTrue(f.due(now: 88)); XCTAssertEqual(f.failures, 1)   // an answer had ended the count
        f.started(now: 88, policy: box); f.done(now: 89, answered: true, policy: box); XCTAssertEqual(f.failures, 0); XCTAssertEqual(f.answers, 3)
    }

    func testTenMinutesIntoASearchAnUnansweredCallWaitsTheSearchFetchSecAsBefore() {
        var f = SearchFetch(); f.began(now: 0)
        f.started(now: 700, policy: box); f.done(now: 701, answered: false, policy: box)
        XCTAssertFalse(f.due(now: 760.9)); XCTAssertTrue(f.due(now: 761))
    }

    func testANewSearchBeginsTheCountsAgain() {
        var f = SearchFetch(); f.began(now: 0); f.started(now: 0, policy: box); f.done(now: 1, answered: false, policy: box)
        f.started(now: 6, policy: box); f.done(now: 7, answered: true, policy: box)
        f.began(now: 500)
        XCTAssertTrue(f.due(now: 500)); XCTAssertEqual(f.failures, 0); XCTAssertEqual(f.answers, 0)
    }

    func testTheMarkNamesTheLinesHeldAndTheNextEngineFindsTheNewOnes() {
        let mark = SearchFetch.mark(now: 1_000, held: ["REALITY-relay-FRA7-443", "WS-www-CleanIP1-443"])
        XCTAssertEqual(mark, "1000|REALITY-relay-FRA7-443,WS-www-CleanIP1-443")
        let now = ["REALITY-relay-FRA7-443", "REALITY-relay-FRA9-443", "WS-www-CleanIP1-443", "REALITY-relay-ALI1-a-443"]
        XCTAssertEqual(SearchFetch.newSince(mark: mark, now: now, at: 1_030), ["REALITY-relay-FRA9-443", "REALITY-relay-ALI1-a-443"])
        XCTAssertEqual(SearchFetch.newSince(mark: mark, now: now, at: 1_060), ["REALITY-relay-FRA9-443", "REALITY-relay-ALI1-a-443"])
        XCTAssertEqual(SearchFetch.newSince(mark: mark, now: now, at: 1_061), [])      // older than a minute: a tunnel that was switched off
        XCTAssertEqual(SearchFetch.newSince(mark: mark, now: now, at: 999), [])        // from the future
        XCTAssertEqual(SearchFetch.newSince(mark: nil, now: now, at: 1_000), [])
        XCTAssertEqual(SearchFetch.newSince(mark: "", now: now, at: 1_000), [])
        XCTAssertEqual(SearchFetch.newSince(mark: "abc|x", now: now, at: 1_000), [])
        XCTAssertEqual(SearchFetch.newSince(mark: "1000", now: now, at: 1_000), [])
        XCTAssertEqual(SearchFetch.newSince(mark: "1000|", now: now, at: 1_000), [])   // a mark that names no line tells nothing
        XCTAssertEqual(SearchFetch.newSince(mark: mark, now: ["REALITY-relay-FRA7-443"], at: 1_000), [])   // the same lines, or fewer: nothing new
    }
}
