import XCTest
@testable import SkyRayCore

/// 4.0.0: the rules that keep a phone on its line (AutoCalm). The Android app's AutoCalmTest holds the same cases
/// (there in milliseconds).
final class AutoCalmTests: XCTestCase {

    func testALineLeftIsReportedFailedOnlyWhenItFailedItsFullWindow() {
        XCTAssertEqual(AutoCalm.moveTrigger(oldLineFailed: true), "failover")
        XCTAssertEqual(AutoCalm.moveTrigger(oldLineFailed: false), "stall")
        // both are words the box's parser knows (linereports.TRIGGERS); it counts a failure under a phone only for "failover"
        XCTAssertTrue(["manual", "connect", "auto", "stall", "refresh", "network", "failover", "first", "search"].contains(AutoCalm.moveTrigger(oldLineFailed: false)))
    }

    func testOtherLinesWaitWhileBytesMove() {
        // a line answers, the customer is using the phone: the lines wait
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, quietFor: 0, screenOff: false, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, quietFor: 5, screenOff: true, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, quietFor: AutoCalm.quietApply - 0.001, screenOff: true, confirmedNone: false))
        // the screen is off and nothing has moved for the quiet window: now
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: nil, quietFor: AutoCalm.quietApply, screenOff: true, confirmedNone: false))
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: nil, quietFor: 3600, screenOff: true, confirmedNone: false))
    }

    func testWithTheScreenOnHalfAMinuteOfReadingIsNotAQuietMoment() {
        // somebody reads a page: no byte for half a minute, the screen on
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, quietFor: AutoCalm.quietApply, screenOff: false, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, quietFor: 120, screenOff: false, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, quietFor: AutoCalm.quietAwake - 0.001, screenOff: false, confirmedNone: false))
        // a phone left lying awake: five minutes without a byte
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: nil, quietFor: AutoCalm.quietAwake, screenOff: false, confirmedNone: false))
    }

    func testASearchTakesTheLinesOnlyWhenTheLinkAnsweredOrItHasLasted() {
        // a search that has just begun: a lift is over in seconds, and what is open would survive it
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: 0, quietFor: 0, screenOff: false, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: 9, quietFor: 0, screenOff: true, confirmedNone: false))
        // apps that ask a dead line in vain are traffic, and a search is no quiet moment: neither the quiet window nor the screen decides
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: 9, quietFor: 3600, screenOff: true, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: AutoCalm.pendingInSearch - 0.001, quietFor: 3600, screenOff: true, confirmedNone: false))
        // the link has answered and no line of the set held is proved to carry: it is the lines
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: 2, quietFor: 0, screenOff: false, confirmedNone: true))
        // …or the search has gone on
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: AutoCalm.pendingInSearch, quietFor: 0, screenOff: false, confirmedNone: false))
        // a confirmation is its own word, searching or not (the caller asks it only while searching)
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: nil, quietFor: 0, screenOff: false, confirmedNone: true))
    }

    func testOneAnswerInTheShortWindowIsNotAVerdict() {
        // three backups (the usual): one answer beside a silent line in use is the race the line in use loses in a bad second of the radio
        XCTAssertFalse(AutoCalm.othersClearlyAnswer(backups: 3, answered: 0))
        XCTAssertFalse(AutoCalm.othersClearlyAnswer(backups: 3, answered: 1))
        XCTAssertTrue(AutoCalm.othersClearlyAnswer(backups: 3, answered: 2))
        XCTAssertTrue(AutoCalm.othersClearlyAnswer(backups: 3, answered: 3))
        // two backups: both; one backup (a subscription of two lines): that one
        XCTAssertFalse(AutoCalm.othersClearlyAnswer(backups: 2, answered: 1))
        XCTAssertTrue(AutoCalm.othersClearlyAnswer(backups: 2, answered: 2))
        XCTAssertTrue(AutoCalm.othersClearlyAnswer(backups: 1, answered: 1))
        XCTAssertFalse(AutoCalm.othersClearlyAnswer(backups: 1, answered: 0))
        XCTAssertFalse(AutoCalm.othersClearlyAnswer(backups: 0, answered: 0))
    }

    func testASearchIsSaidOnTheScreenOnceItLastsOrIsConfirmed() {
        XCTAssertFalse(AutoCalm.shown(searchingFor: 0, confirmed: false))
        XCTAssertFalse(AutoCalm.shown(searchingFor: AutoCalm.searchShownAfter - 0.001, confirmed: false))
        XCTAssertTrue(AutoCalm.shown(searchingFor: AutoCalm.searchShownAfter, confirmed: false))
        XCTAssertTrue(AutoCalm.shown(searchingFor: 0, confirmed: true))
        // the engine counts from the moment THIS search was entered: on a network that drops again and again every gap is a new one
        XCTAssertTrue(AutoCalm.shown(searchingFor: 120, confirmed: false))
    }

    func testAnotherUserIdCannotWaitOtherAddressesCan() {
        func line(_ link: String, _ remark: String) -> Line {
            Line(id: UUID().uuidString, link: link, remark: remark, transport: nil, endpointLabel: nil, port: 443, order: 0, outboundJSON: "{}")
        }
        let one = "11111111-aaaa-4bbb-8ccc-000000000001", two = "22222222-aaaa-4bbb-8ccc-000000000002"
        let q = "?security=reality&sni=example.org&flow=xtls-rprx-vision&note=a@b"   // an "@" after the address is no user id
        let a = LineReport.fingerprint([
            line("vless://\(one)@185.1.2.3:443\(q)#x", "EthaVPN-REALITY-relay-FRA9-443"),
            line("vless://\(one)@[2a01:4f8::7]:443\(q)#y", "EthaVPN-REALITY-relay-FRA4-443")])
        let otherAddress = LineReport.fingerprint([
            line("vless://\(one)@185.1.2.3:443\(q)#x", "EthaVPN-REALITY-relay-FRA9-443"),
            line("vless://\(one)@45.9.8.7:443\(q)#y", "EthaVPN-REALITY-relay-FRA17-2-443")])
        let otherId = LineReport.fingerprint([
            line("vless://\(two)@185.1.2.3:443\(q)#x", "EthaVPN-REALITY-relay-FRA9-443"),
            line("vless://\(two)@[2a01:4f8::7]:443\(q)#y", "EthaVPN-REALITY-relay-FRA4-443")])
        XCTAssertEqual(LineReport.userIds(a), [one])                                          // an IPv6 address has colons of its own
        XCTAssertNotEqual(a, otherAddress)
        XCTAssertEqual(LineReport.userIds(a), LineReport.userIds(otherAddress))              // the same identity: the lines wait
        XCTAssertNotEqual(LineReport.userIds(a), LineReport.userIds(otherId))                // another identity: at once
        XCTAssertEqual(LineReport.userIds(""), [])
        XCTAssertEqual(LineReport.userIds(LineReport.fingerprint([line("vless://185.1.2.3:443#x", "EthaVPN-X-1-443")])), [])   // a line without an id names none
        XCTAssertEqual(LineReport.userIds(LineReport.fingerprint([line("vmess://eyJhZGQiOiIxLjIuMy40In0=#x", "EthaVPN-X-2-443")])), [])   // nor one whose link holds none in the clear
    }

    func testTheWindowsAreWhatTheNotesSay() {
        XCTAssertEqual(AutoCalm.quietApply, 30)
        XCTAssertEqual(AutoCalm.quietAwake, 300)
        XCTAssertEqual(AutoCalm.pendingInSearch, 30)
        XCTAssertEqual(AutoCalm.searchShownAfter, 5)
        XCTAssertEqual(AutoCalm.secondLook, 3)
    }

    // MARK: 4.0.2

    func testAFailedTestIsAskedAgainWhileThePhonesOwnBytesPass() {
        // the line in use found no answer in its window; what came back for the phone's own apps through the tunnel meanwhile decides
        XCTAssertFalse(AutoCalm.carried(backBytes: 0))
        XCTAssertFalse(AutoCalm.carried(backBytes: AutoCalm.carryMinBytes - 1))       // a keep-alive, a push: says nothing
        XCTAssertTrue(AutoCalm.carried(backBytes: AutoCalm.carryMinBytes))
        XCTAssertTrue(AutoCalm.carried(backBytes: 5_000_000))
        // the engine hands -1 where the counters began again: that is no traffic
        XCTAssertFalse(AutoCalm.carried(backBytes: -1))
        XCTAssertEqual(AutoCalm.carryMinBytes, 4_096)
    }

    func testAPullIsBelievedUnlessTheLineCarriedInBulkMeanwhile() {
        // a line the network has soft-killed lets a handshake's few kilobytes through and nothing more: its pull is believed
        XCTAssertFalse(AutoCalm.carriedBulk(backBytes: 0))
        XCTAssertFalse(AutoCalm.carriedBulk(backBytes: AutoCalm.carryMinBytes))
        XCTAssertFalse(AutoCalm.carriedBulk(backBytes: AutoCalm.carryBulkBytes - 1))
        XCTAssertFalse(AutoCalm.carriedBulk(backBytes: -1))
        // half of what the pull itself asks for came back for the phone's own apps: the line carries
        XCTAssertTrue(AutoCalm.carriedBulk(backBytes: AutoCalm.carryBulkBytes))
        XCTAssertTrue(AutoCalm.carriedBulk(backBytes: 2_000_000))
        XCTAssertEqual(AutoCalm.carryBulkBytes, 65_536)
        XCTAssertTrue(AutoCalm.carryBulkBytes > AutoCalm.carryMinBytes)
    }
}
