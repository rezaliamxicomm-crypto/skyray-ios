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

    func testAnAnsweredCallIsFollowedAfter20SecondsTwiceThenEverySearchFetchSec() {
        var f = SearchFetch(); f.began(now: 0); f.started(now: 0, policy: box)
        f.done(now: 1, answered: true, policy: box); XCTAssertFalse(f.due(now: 20.9)); XCTAssertTrue(f.due(now: 21))     // the engine's confirmed call comes in between by itself
        f.started(now: 3, policy: box); f.done(now: 4, answered: true, policy: box); XCTAssertFalse(f.due(now: 23.9)); XCTAssertTrue(f.due(now: 24))   // …and the box gives a phone still searching more lines twenty seconds on
        f.started(now: 24, policy: box); f.done(now: 25, answered: true, policy: box); XCTAssertFalse(f.due(now: 84.9)); XCTAssertTrue(f.due(now: 85))
        f.started(now: 85, policy: box); f.done(now: 86, answered: false, policy: box); XCTAssertTrue(f.due(now: 91)); XCTAssertEqual(f.failures, 1)   // an answer had ended the count
        f.started(now: 91, policy: box); f.done(now: 92, answered: true, policy: box); XCTAssertEqual(f.failures, 0); XCTAssertEqual(f.answers, 4)
    }

    func testACallOfAnEarlierSearchSaysNothingOfThisOne() {
        var f = SearchFetch(); f.began(now: 0)
        let first = f.started(now: 0, policy: box)          // a call goes out…
        f.began(now: 8)                                     // …the search ends and another begins while it is out
        XCTAssertTrue(f.due(now: 8))
        f.done(now: 9, answered: false, policy: box, of: first)   // the old call ends: it changes nothing
        XCTAssertTrue(f.due(now: 9)); XCTAssertEqual(f.failures, 0); XCTAssertEqual(f.answers, 0)
        let second = f.started(now: 9, policy: box); f.done(now: 10, answered: true, policy: box, of: second)
        XCTAssertEqual(f.answers, 1); XCTAssertFalse(f.due(now: 29.9)); XCTAssertTrue(f.due(now: 30))
    }

    func testASearchThatBeginsRightAfterTheLastOneEndedIsTheSameSearch() {
        // the audit's chain: a call brings other lines, the tunnel reloads on them, they do not answer either, Searching begins again —
        // and the call that used to go out "at once" every time now keeps the pace of the search it belongs to
        var f = SearchFetch(); f.began(now: 0)
        let e = f.started(now: 0, policy: box); f.done(now: 2, answered: true, policy: box, of: e)      // the first call: answered, it brought other lines
        f.ended(now: 2.5)                                                                              // the engine is stopped for the reload
        f.began(now: 9)                                                                                // the new engine: its lines do not answer, Searching again
        XCTAssertEqual(f.episode, e); XCTAssertEqual(f.answers, 1)
        XCTAssertFalse(f.due(now: 9)); XCTAssertFalse(f.due(now: 21.9)); XCTAssertTrue(f.due(now: 22))   // not at once: twenty seconds after the answered call
        f.started(now: 22, policy: box); f.done(now: 23, answered: true, policy: box); f.ended(now: 23.5); f.began(now: 30)
        XCTAssertFalse(f.due(now: 42.9)); XCTAssertTrue(f.due(now: 43))
        f.started(now: 43, policy: box); f.done(now: 44, answered: true, policy: box); f.ended(now: 44.5); f.began(now: 51)
        XCTAssertFalse(f.due(now: 103.9)); XCTAssertTrue(f.due(now: 104))                              // from the third answered call on: every searchFetchSec, however often the tunnel reloads
        f.noteConfirmed(); f.ended(now: 104.5); f.began(now: 110)
        XCTAssertTrue(f.confirmed)                                                                     // "every line failed" is told once a search, not once an engine
    }

    func testASearchLongAfterTheLastOneIsANewSearch() {
        var f = SearchFetch(); f.began(now: 0)
        let e = f.started(now: 0, policy: box); f.done(now: 1, answered: true, policy: box, of: e); f.noteConfirmed()
        f.ended(now: 5)                                                                                // a line answered: the search is over
        f.began(now: 5 + SearchFetch.resumeWithin + 1)                                                 // …and two minutes later another begins
        XCTAssertEqual(f.episode, e + 1); XCTAssertEqual(f.answers, 0); XCTAssertFalse(f.confirmed)
        XCTAssertTrue(f.due(now: 5 + SearchFetch.resumeWithin + 1))                                    // its first call at once
        f.ended(now: 200); f.ended(now: 260)                                                           // ended twice (the search, then the engine): the first time counts
        f.began(now: 200 + SearchFetch.resumeWithin)                                                   // exactly at the edge: still the same search
        XCTAssertEqual(f.episode, e + 1)
    }

    func testASearchEndedForGoodIsNotResumed() {
        var f = SearchFetch(); f.began(now: 0)
        let e = f.started(now: 0, policy: box); f.done(now: 1, answered: true, policy: box, of: e)
        f.started(now: 21, policy: box); f.done(now: 22, answered: true, policy: box); f.started(now: 42, policy: box); f.done(now: 43, answered: true, policy: box)   // three answered calls: the next is a minute on
        XCTAssertFalse(f.due(now: 60))
        f.reset()                                                                                      // the VPN is switched off…
        f.began(now: 61)                                                                               // …and on again: no line answers still
        XCTAssertEqual(f.episode, e + 1); XCTAssertEqual(f.answers, 0)
        XCTAssertTrue(f.due(now: 61))                                                                  // a new search: its call at once
        XCTAssertEqual(f.beganAt, 61)
        f.ended(now: 70); f.began(now: 75)
        XCTAssertEqual(f.beganAt, 61)                                                                  // a resumed search keeps its beginning: the ten-minute rules count from there
    }

    func testACallThatWasNotMadeIsAskedAgainSoonAndCountsAsNothing() {
        var f = SearchFetch(); f.began(now: 0); f.started(now: 0, policy: box)
        f.skipped(now: 0.1, policy: box)
        XCTAssertEqual(f.answers, 0); XCTAssertEqual(f.failures, 0)
        XCTAssertFalse(f.due(now: 20)); XCTAssertTrue(f.due(now: 20.1))
    }

    func testAfterTenMinutesACallWaitsForThePhoneToBeInUse() {
        var f = SearchFetch(); f.began(now: 0)
        XCTAssertTrue(f.allowed(now: 599, warm: false, watched: false, lastStart: 590))      // the first ten minutes: freely
        XCTAssertFalse(f.allowed(now: 700, warm: false, watched: false, lastStart: 650))     // later, nobody using the phone: not every minute
        XCTAssertTrue(f.allowed(now: 700, warm: true, watched: false, lastStart: 650))       // traffic is trying
        XCTAssertTrue(f.allowed(now: 700, warm: false, watched: true, lastStart: 650))       // the app is on screen
        XCTAssertTrue(f.allowed(now: 1250, warm: false, watched: false, lastStart: 650))     // …but once in ten minutes all the same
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
