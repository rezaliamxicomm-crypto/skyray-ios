import XCTest
@testable import SkyRayCore

final class BackupsTests: XCTestCase {
    func r(_ id: String, _ ip: String) -> Backups.Line { Backups.Line(id: id, server: ip, label: "REALITY-relay-\(id)-443") }
    func w(_ id: String, _ ip: String) -> Backups.Line { Backups.Line(id: id, server: ip, label: "WS-www-\(id)-443") }
    var cur: Backups.Line { r("FRA7", "203.0.113.9") }

    func testARangeIsTheBlockOfAddressesWithItsKind() {
        XCTAssertEqual(Backups.range(cur), "relay/203.0.113")
        XCTAssertEqual(Backups.range(w("CleanIP1", "104.16.1.7")), "cf/104.16.1")
        XCTAssertEqual(Backups.range(r("X", "2001:db8:1:2::9")), "relay/2001:db8:1:2")
        XCTAssertEqual(Backups.range(w("C", " WWW.Example.org ")), "cf/www.example.org")
        XCTAssertEqual(Backups.range(Backups.Line(id: "x", server: nil, label: nil)), "/")
        XCTAssertEqual(Backups.kind(cur), "relay")
        XCTAssertEqual(Backups.kind(Backups.Line(id: "x", server: "1.1.1.1", label: "XHTTP-api-CleanIP1-443")), "cf")
        XCTAssertEqual(Backups.kind(Backups.Line(id: "x", server: "1.1.1.1", label: "other")), "")
    }

    func testTheServerOfAShareLink() {
        XCTAssertEqual(Backups.server(ofLink: "vless://00000000-0000-4000-8000-000000000001@203.0.113.9:443?encryption=none&type=tcp#EthaVPN-REALITY-relay-FRA7-443"), "203.0.113.9")
        XCTAssertEqual(Backups.server(ofLink: "vless://id@[2001:db8::7]:443?type=ws#x"), "2001:db8::7")
        XCTAssertEqual(Backups.server(ofLink: "vless://id@www.example.org:8443#x"), "www.example.org")
        XCTAssertEqual(Backups.server(ofLink: "vless://id@198.51.100.5:443"), "198.51.100.5")
        XCTAssertNil(Backups.server(ofLink: "not a link")); XCTAssertNil(Backups.server(ofLink: "vless://id@:443?x"))
    }

    func testThreeBackupsComeFromOtherRangesThanTheLineInUseAndThanEachOther() {
        let pref = [r("FRA7-2", "203.0.113.20"), r("FRA9", "198.51.100.5"), r("FRA9-2", "198.51.100.6"), r("FRA12", "192.0.2.4"), r("ALI1", "100.64.1.1")]
        XCTAssertEqual(Backups.pick(current: cur, preferred: pref), ["FRA9", "FRA12", "ALI1"])   // not the line in use's own block, not a second line of a block already taken
    }

    func testShortOfThreeRangesTheRestFillInTheirOrder() {
        let pref = [r("FRA7-2", "203.0.113.20"), r("FRA9", "198.51.100.5"), r("FRA9-2", "198.51.100.6")]
        XCTAssertEqual(Backups.pick(current: cur, preferred: pref), ["FRA9", "FRA7-2", "FRA9-2"])
        XCTAssertEqual(Backups.pick(current: cur, preferred: pref, count: 1), ["FRA9"])
    }

    func testOneOfTheThreeIsOfTheOtherKindWhenThePhoneHoldsOne() {
        let pref = [r("FRA9", "198.51.100.5"), r("FRA12", "192.0.2.4"), r("ALI1", "100.64.1.1"), w("CleanIP2", "104.16.2.2"), w("CleanIP4", "104.16.4.4")]
        XCTAssertEqual(Backups.pick(current: cur, preferred: pref), ["FRA9", "FRA12", "CleanIP2"])   // a network can drop a whole kind: one bet on the other
        let cf = w("CleanIP1", "104.16.1.1")
        XCTAssertEqual(Backups.pick(current: cf, preferred: [w("CleanIP2", "104.16.2.2"), r("FRA9", "198.51.100.5"), r("FRA12", "192.0.2.4"), r("ALI1", "100.64.1.1")]),
                       ["CleanIP2", "FRA9", "FRA12"])   // the other kind is among them already
    }

    func testLinesHeldAsFailedOnlyMakeUpTheCount() {
        let live = [r("FRA9", "198.51.100.5"), r("FRA9-2", "198.51.100.6")]
        let dead = [r("FRA12", "192.0.2.4"), w("CleanIP5", "104.16.5.5")]
        XCTAssertEqual(Backups.pick(current: cur, preferred: live, count: 3, fill: dead), ["FRA9", "FRA9-2", "FRA12"])   // a live line of a block already taken before a failed line of a new one; a failed line of the other kind takes nobody's place
        XCTAssertEqual(Backups.pick(current: cur, preferred: live, count: 2, fill: dead), ["FRA9", "FRA9-2"])
        XCTAssertEqual(Backups.pick(current: cur, preferred: [], count: 3, fill: dead), ["FRA12", "CleanIP5"])
        XCTAssertEqual(Backups.pick(current: cur, preferred: []), [])
    }

    func testTheLineInUseIsNeverItsOwnBackupAndNoLineIsTakenTwice() {
        XCTAssertEqual(Backups.pick(current: cur, preferred: [cur, r("FRA9", "198.51.100.5"), r("FRA9", "198.51.100.5")], count: 3, fill: [r("FRA9", "198.51.100.5"), cur]), ["FRA9"])
        XCTAssertEqual(Backups.pick(current: cur, preferred: [r("FRA9", "198.51.100.5")], count: 0), [])
    }
}
