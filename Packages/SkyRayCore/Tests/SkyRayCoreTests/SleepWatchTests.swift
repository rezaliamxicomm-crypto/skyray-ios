import XCTest
@testable import SkyRayCore

/// 3.1.2: a measurement the phone slept under is no measurement (SleepWatch).
final class SleepWatchTests: XCTestCase {
    private let began = SleepWatch(wall: 1_000_000, mono: 5_000, sleeps: 3)

    func testAwakeAllTheWayIsAMeasurement() {
        // four seconds on both clocks: a probe that ran out its window on a phone that was awake — a real failure, to be believed
        XCTAssertFalse(began.slept(wall: 1_000_004, mono: 5_004, sleeps: 3, asleepNow: false))
        // the two clocks are read one after the other: a little apart is nothing
        XCTAssertFalse(began.slept(wall: 1_000_004.5, mono: 5_004, sleeps: 3, asleepNow: false))
        // exactly the slack is not over it
        XCTAssertFalse(began.slept(wall: 1_000_005, mono: 5_004, sleeps: 3, asleepNow: false))
        // nothing passed at all
        XCTAssertFalse(began.slept(wall: 1_000_000, mono: 5_000, sleeps: 3, asleepNow: false))
    }

    func testAnAnnouncedSleepVoidsIt() {
        // slept and woke meanwhile, the clocks agreeing (a sleep too short to show on them)
        XCTAssertTrue(began.slept(wall: 1_000_004, mono: 5_004, sleeps: 4, asleepNow: false))
        // going to sleep at this moment
        XCTAssertTrue(began.slept(wall: 1_000_001, mono: 5_001, sleeps: 3, asleepNow: true))
    }

    func testClocksThatDriftedApartVoidIt() {
        // a quarter of an hour in a pocket, one second awake, nothing announced: the clocks say it
        XCTAssertTrue(began.slept(wall: 1_000_900, mono: 5_001, sleeps: 3, asleepNow: false))
        // a second and a half ahead is over the slack
        XCTAssertTrue(began.slept(wall: 1_000_005.5, mono: 5_004, sleeps: 3, asleepNow: false))
    }

    func testAWallClockSetBackIsNoSleep() {
        XCTAssertFalse(began.slept(wall: 999_000, mono: 5_004, sleeps: 3, asleepNow: false))
    }

    func testHowFarTheClocksRanApartIsTheSleepsLength() {
        XCTAssertEqual(began.ahead(wall: 1_000_900, mono: 5_001), 899, accuracy: 0.001)   // a quarter of an hour in a pocket
        XCTAssertEqual(began.ahead(wall: 1_000_004, mono: 5_004), 0, accuracy: 0.001)     // awake all the way
        XCTAssertEqual(began.ahead(wall: 999_000, mono: 5_004), 0, accuracy: 0.001)       // a wall clock set back is no negative sleep
    }
}
