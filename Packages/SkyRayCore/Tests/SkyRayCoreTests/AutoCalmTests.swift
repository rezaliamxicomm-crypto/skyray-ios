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
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, sinceTraffic: 0, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, sinceTraffic: 5, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: nil, sinceTraffic: AutoCalm.quietApply - 0.001, confirmedNone: false))
        // nothing has moved for the quiet window: now
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: nil, sinceTraffic: AutoCalm.quietApply, confirmedNone: false))
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: nil, sinceTraffic: 3600, confirmedNone: false))
    }

    func testASearchTakesTheLinesOnlyWhenTheLinkAnsweredOrItHasLasted() {
        // a search that has just begun: a lift is over in seconds, and what is open would survive it
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: 0, sinceTraffic: 0, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: 9, sinceTraffic: 0, confirmedNone: false))
        // apps that ask a dead line in vain are traffic: the quiet window is not what a search waits for
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: 9, sinceTraffic: 3600, confirmedNone: false))
        XCTAssertFalse(AutoCalm.applyNow(searchingFor: AutoCalm.pendingInSearch - 0.001, sinceTraffic: 3600, confirmedNone: false))
        // the link has answered and no line of the set held did: it is the lines
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: 2, sinceTraffic: 0, confirmedNone: true))
        // …or the search has gone on
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: AutoCalm.pendingInSearch, sinceTraffic: 0, confirmedNone: false))
        // a confirmation is its own word, searching or not (the caller asks it only while searching)
        XCTAssertTrue(AutoCalm.applyNow(searchingFor: nil, sinceTraffic: 0, confirmedNone: true))
    }

    func testASearchIsSaidOnTheScreenOnceItLastsOrIsConfirmed() {
        XCTAssertFalse(AutoCalm.shown(searchingFor: 0, confirmed: false))
        XCTAssertFalse(AutoCalm.shown(searchingFor: AutoCalm.searchShownAfter - 0.001, confirmed: false))
        XCTAssertTrue(AutoCalm.shown(searchingFor: AutoCalm.searchShownAfter, confirmed: false))
        XCTAssertTrue(AutoCalm.shown(searchingFor: 0, confirmed: true))
        // a search that goes on across a reload counts from its own beginning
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
        XCTAssertEqual(AutoCalm.pendingInSearch, 30)
        XCTAssertEqual(AutoCalm.searchShownAfter, 10)
    }
}
