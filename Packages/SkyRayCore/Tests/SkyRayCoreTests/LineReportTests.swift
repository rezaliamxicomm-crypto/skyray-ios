import XCTest
@testable import SkyRayCore

final class LineReportTests: XCTestCase {
    func testALabelIsTheNameWithoutOurPrefix() {
        XCTAssertEqual(LineReport.label("EthaVPN-REALITY-relay-FRA9-443"), "REALITY-relay-FRA9-443")
        XCTAssertEqual(LineReport.label(" EthaVPN-XHTTP-api-CleanIP1-443 "), "XHTTP-api-CleanIP1-443")
        XCTAssertNil(LineReport.label("Some other provider"))
        XCTAssertNil(LineReport.label("EthaVPN-with spaces-443"))
        XCTAssertNil(LineReport.label(nil))
    }

    func testTheHeaderCarriesEveryMeasuredLineOfOurs() {
        let h = LineReport.build(now: Date(timeIntervalSince1970: 1_761_770_000.9), trigger: "manual", inUseRemark: "EthaVPN-REALITY-relay-FRA9-443", switched: true, results: [
            ("EthaVPN-REALITY-relay-FRA9-443", 298), ("EthaVPN-XHTTP-api-CleanIP1-443", -1), ("EthaVPN-WS-ECH3-CleanIP2-443", 0), ("Other provider line", 120)])
        XCTAssertEqual(h, "v=1;t=1761770000;trig=manual;use=REALITY-relay-FRA9-443;sw=1;l=REALITY-relay-FRA9-443:298,XHTTP-api-CleanIP1-443:-1")
        XCTAssertNil(LineReport.build(now: Date(), trigger: "auto", inUseRemark: nil, switched: false, results: [("Other", 5), ("EthaVPN-X-y-z-1", 0)]))
    }

    func testTheHeaderStaysSmall() throws {
        let many = (1...200).map { ("EthaVPN-XHTTP-api-CleanIP\($0)-443", Int64($0)) }
        let h = try XCTUnwrap(LineReport.build(now: Date(), trigger: "auto", inUseRemark: nil, switched: false, results: many))
        XCTAssertEqual(h.components(separatedBy: "l=")[1].split(separator: ",").count, LineReport.maxLines)
        XCTAssertLessThan(h.count, 4096)
    }

    func testTheFingerprintIgnoresOrderAndIds() {
        func line(_ id: String, _ link: String) -> Line { Line(id: id, link: link, remark: "r", transport: nil, endpointLabel: nil, port: nil, order: 0, outboundJSON: "{}") }
        let a = LineReport.fingerprint([line("1", "vless://u@1.1.1.1:443#x"), line("2", "vless://u@2.2.2.2:443#y")])
        let b = LineReport.fingerprint([line("9", "vless://u@2.2.2.2:443#y"), line("8", "vless://u@1.1.1.1:443#x")])
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, LineReport.fingerprint([line("1", "vless://u@1.1.1.1:443#x"), line("2", "vless://u@3.3.3.3:443#y")]))
    }

    func testTheFingerprintIgnoresCloudflaresEchConfigurationButNotTheRest() {
        func line(_ link: String) -> Line { Line(id: UUID().uuidString, link: link, remark: "EthaVPN-WS-www-CleanIP1-ECH3-443", transport: "WS", endpointLabel: nil, port: 443, order: 0, outboundJSON: "{}") }
        let a = "vless://u1@1.1.1.1:443?type=ws&security=tls&sni=www.example.org&ech=AAAAconfigOne#x"
        let b = "vless://u1@1.1.1.1:443?type=ws&security=tls&sni=www.example.org&ech=BBBBconfigTwo#x"
        XCTAssertEqual(LineReport.fingerprint([line(a)]), LineReport.fingerprint([line(b)]))
        XCTAssertNotEqual(LineReport.fingerprint([line(a)]), LineReport.fingerprint([line(a.replacingOccurrences(of: "u1@", with: "u2@"))]))   // a new user id is a change
        XCTAssertNotEqual(LineReport.fingerprint([line(a)]), LineReport.fingerprint([line(a.replacingOccurrences(of: "1.1.1.1", with: "2.2.2.2"))]))
        // the XHTTP download leg carries the configuration inside extra=
        let extra1 = "%7B%22downloadSettings%22%3A%7B%22address%22%3A%22d.example.org%22%2C%22tlsSettings%22%3A%7B%22serverName%22%3A%22d.example.org%22%2C%22echConfigList%22%3A%22AAAA%22%7D%7D%7D"
        let extra2 = "%7B%22downloadSettings%22%3A%7B%22address%22%3A%22d.example.org%22%2C%22tlsSettings%22%3A%7B%22serverName%22%3A%22d.example.org%22%2C%22echConfigList%22%3A%22BBBB%22%7D%7D%7D"
        let x1 = "vless://u1@1.1.1.1:443?type=xhttp&extra=\(extra1)&ech=AAAA#x"
        let x2 = "vless://u1@1.1.1.1:443?type=xhttp&extra=\(extra2)&ech=BBBB#x"
        XCTAssertEqual(LineReport.fingerprint([line(x1)]), LineReport.fingerprint([line(x2)]))
        let x3 = "vless://u1@1.1.1.1:443?type=xhttp&extra=\(extra1.replacingOccurrences(of: "d.example.org", with: "e.example.org"))&ech=AAAA#x"
        XCTAssertNotEqual(LineReport.fingerprint([line(x1)]), LineReport.fingerprint([line(x3)]))   // another download host is a change
        XCTAssertEqual(LineReport.stableLink("vless://u@h:443"), "vless://u@h:443")
        XCTAssertEqual(LineReport.stableLink("vless://u@h:443?ech=zzz"), "vless://u@h:443")
    }

    func testTheRateRidesAfterTheSwitchFlagOnlyWhenThereIsOne() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let with = LineReport.build(now: now, trigger: "auto", inUseRemark: "EthaVPN-REALITY-relay-FRA4-443", switched: false, results: [("EthaVPN-REALITY-relay-FRA4-443", 200)], rateKbps: 18500)
        XCTAssertEqual(with, "v=1;t=1800000000;trig=auto;use=REALITY-relay-FRA4-443;sw=0;r=18500;l=REALITY-relay-FRA4-443:200")
        let without = LineReport.build(now: now, trigger: "auto", inUseRemark: "EthaVPN-REALITY-relay-FRA4-443", switched: false, results: [("EthaVPN-REALITY-relay-FRA4-443", 200)])
        XCTAssertEqual(without, "v=1;t=1800000000;trig=auto;use=REALITY-relay-FRA4-443;sw=0;l=REALITY-relay-FRA4-443:200")
    }

    func testThePullsRideAfterTheConnectTimes() {
        let h = LineReport.build(now: Date(timeIntervalSince1970: 1_761_770_000), trigger: "stall", inUseRemark: "EthaVPN-REALITY-relay-FRA9-443", switched: false,
                                 results: [("EthaVPN-REALITY-relay-FRA9-443", 160)],
                                 pulls: [LineReport.Pull(label: "REALITY-relay-FRA9-443", got: 128, want: 128, ms: 940, why: "c", end: "f"),
                                         LineReport.Pull(label: "REALITY-relay-FRA3-443", got: 12, want: 128, ms: 5000, why: "s", end: "i"),
                                         LineReport.Pull(label: "bad label", got: 1, want: 1, ms: 1, why: "w"),
                                         LineReport.Pull(label: "REALITY-relay-FRA5-443", got: -3, want: 64, ms: 10, why: ""),
                                         LineReport.Pull(label: "REALITY-relay-FRA1-443", got: 90, want: 128, ms: 15000, why: "h", end: "w"),
                                         LineReport.Pull(label: "REALITY-relay-FRA2-443", got: 64, want: 64, ms: 300, why: "c")])
        XCTAssertEqual(h, "v=1;t=1761770000;trig=stall;use=REALITY-relay-FRA9-443;sw=0;l=REALITY-relay-FRA9-443:160;" +
                       "p=REALITY-relay-FRA9-443:128/128/940/c/f,REALITY-relay-FRA3-443:12/128/5000/s/i,REALITY-relay-FRA5-443:0/64/10/o/i," +
                       "REALITY-relay-FRA1-443:90/128/15000/h/w,REALITY-relay-FRA2-443:64/64/300/c/f")
        XCTAssertTrue(LineReport.Pull(label: "x", got: 128, want: 128, ms: 1, why: "c", end: "f").carries)
        XCTAssertTrue(LineReport.Pull(label: "x", got: 90, want: 128, ms: 1, why: "c", end: "w").carries)
        XCTAssertTrue(LineReport.Pull(label: "x", got: 64, want: 64, ms: 1, why: "c").carries)
        XCTAssertFalse(LineReport.Pull(label: "x", got: 12, want: 128, ms: 1, why: "c", end: "i").carries)
        XCTAssertFalse(LineReport.Pull(label: "x", got: 0, want: 128, ms: 1, why: "c", end: "e").carries)
        XCTAssertFalse(LineReport.Pull(label: "x", got: 0, want: 128, ms: 1, why: "c", end: "w").carries)
        XCTAssertFalse(LineReport.Pull(label: "x", got: 3, want: 16, ms: 1, why: "c").carries)
        let many = (1...40).map { LineReport.Pull(label: "L\($0)-1-x-443", got: 1, want: 1, ms: 1, why: "w") }
        let tail = LineReport.build(now: Date(timeIntervalSince1970: 0), trigger: "auto", inUseRemark: nil, switched: false, results: [("EthaVPN-A-1-x-443", 5)], pulls: many)!
            .components(separatedBy: "p=")[1].split(separator: ",")
        XCTAssertEqual(tail.count, LineReport.maxPulls)
        XCTAssertTrue(tail.last!.hasPrefix("L40-1-x-443:"))   // the newest kept
        XCTAssertEqual(LineReport.build(now: Date(timeIntervalSince1970: 0), trigger: "auto", inUseRemark: nil, switched: false, results: [("EthaVPN-A-1-x-443", 5)]),
                       "v=1;t=0;trig=auto;use=;sw=0;l=A-1-x-443:5")   // none: as before
    }

    func testTheConnectTimesRideAfterTheLinesOnlyForLinesNamedThere() {
        let h = LineReport.build(now: Date(timeIntervalSince1970: 1_800_000_000), trigger: "manual", inUseRemark: "EthaVPN-REALITY-relay-FRA4-443", switched: false, results: [
            ("EthaVPN-REALITY-relay-FRA4-443", 200), ("EthaVPN-WS-www-CleanIP1-443", -1), ("EthaVPN-XHTTP-www-CleanIP1-443", 0)],   // the third not measured
            colds: ["EthaVPN-REALITY-relay-FRA4-443": 540, "EthaVPN-XHTTP-www-CleanIP1-443": 900, "EthaVPN-WS-www-CleanIP1-443": -1])
        XCTAssertEqual(h, "v=1;t=1800000000;trig=manual;use=REALITY-relay-FRA4-443;sw=0;l=REALITY-relay-FRA4-443:200,WS-www-CleanIP1-443:-1;c=REALITY-relay-FRA4-443:540")
    }

    /// 3.0.2: the fetch adds whether the VPN is up when it carries the report; nothing is added to no report.
    func testTheTunnelsMemoryForTheOperator() {
        XCTAssertEqual(LineReport.memory(now: 23.44, peak: 31.02, fetches: 2, skips: 0), "now=23.4;peak=31.0;tf=2;sk=0")
        XCTAssertEqual(LineReport.memory(now: 30, peak: nil, fetches: nil, skips: nil), "now=30.0;peak=30.0;tf=0;sk=0")
        XCTAssertEqual(LineReport.memory(now: 30, peak: 12, fetches: 1, skips: 3), "now=30.0;peak=30.0;tf=1;sk=3")   // a peak below the present reading is the present reading
        XCTAssertNil(LineReport.memory(now: nil, peak: 30, fetches: 1, skips: 0)); XCTAssertNil(LineReport.memory(now: -1, peak: 30, fetches: 1, skips: 0))
    }

    func testTheFetchSaysWhetherTheVpnIsOn() {
        let report = "v=1;t=1800000000;trig=search;use=REALITY-relay-FRA4-443;sw=0;l=REALITY-relay-FRA4-443:-1"
        XCTAssertEqual(LineReport.withVpn(report, vpnUp: true), report + ";on=1")
        XCTAssertEqual(LineReport.withVpn(report, vpnUp: false), report + ";on=0")
        XCTAssertEqual(LineReport.withVpn("", vpnUp: true), "")
        XCTAssertEqual(LineReport.withVpn("", vpnUp: false), "")
    }

    func testTheReportSaysWhatThePhoneWasLikeWhenItWasMade() {
        let report = "v=1;t=1800000000;trig=search;use=REALITY-relay-FRA4-443;sw=0;l=REALITY-relay-FRA4-443:-1"
        XCTAssertEqual(LineReport.withPhone(report, net: false, lowPower: true), report + ";net=0;pw=1")
        XCTAssertEqual(LineReport.withPhone(report, net: true, lowPower: false), report + ";net=1;pw=0")
        XCTAssertEqual(LineReport.withPhone("", net: false, lowPower: true), "")
        // and the fetch still adds whether the VPN is up, after it
        XCTAssertEqual(LineReport.withVpn(LineReport.withPhone(report, net: false, lowPower: false), vpnUp: true), report + ";net=0;pw=0;on=1")
    }

    func testTheReportCarriesWhatTheNewRulesDid() {
        let r = "v=1;t=1700000000;trig=auto;use=FRA2;sw=0;l=FRA2:120"
        // nothing done: nothing added (a box that does not know the key sees the report it always saw)
        let since: Int64 = 1_764_806_400                                                       // the second the tunnel's engine started
        XCTAssertEqual(LineReport.withCalm(r, k: [0, 0, 0], since: since), r)
        // totals since that start, and the start with them: the box takes the last it holds of each start
        XCTAssertEqual(LineReport.withCalm(r, k: [3, 2, 1], since: since), r + ";k=3/2/1/1764806400")
        XCTAssertEqual(LineReport.withCalm(r, k: [0, 0, 4], since: since), r + ";k=0/0/4/1764806400")
        XCTAssertEqual(LineReport.withCalm(r, k: [123456, -2, 1], since: since), r + ";k=9999/0/1/1764806400")   // bounded, never negative
        XCTAssertEqual(LineReport.withCalm(r, k: [1, 0, 0], since: Int64.max), r + ";k=1/0/0/9999999999")        // a clock gone wild stays ten digits
        XCTAssertEqual(LineReport.withCalm(r, k: [1, 1, 1], since: 0), r)                      // an engine that never started says nothing
        XCTAssertEqual(LineReport.withCalm("", k: [1, 1, 1], since: since), "")                // no report stays none
        // the phone's own state and the VPN's follow it as before
        XCTAssertEqual(LineReport.withVpn(LineReport.withPhone(LineReport.withCalm(r, k: [1, 1, 0], since: since), net: true, lowPower: false), vpnUp: true),
                       r + ";k=1/1/0/1764806400;net=1;pw=0;on=1")
        // …and a kept report told that the network has gone keeps its `k`
        XCTAssertEqual(LineReport.netGone(r + ";k=1/1/0/1764806400;net=1;pw=0"), r + ";k=1/1/0/1764806400;net=0;pw=0")
    }

    func testAKeptReportIsToldThatTheNetworkHasGone() {
        let report = "v=1;t=1800000000;trig=search;use=REALITY-relay-FRA4-443;sw=0;l=REALITY-relay-FRA4-443:-1"
        XCTAssertEqual(LineReport.netGone(report + ";net=1;pw=0"), report + ";net=0;pw=0")
        XCTAssertEqual(LineReport.netGone(report + ";net=0;pw=0"), report + ";net=0;pw=0")
        XCTAssertEqual(LineReport.netGone(report + ";pw=0"), report + ";pw=0;net=0")     // it said nothing of the network
        XCTAssertEqual(LineReport.netGone(""), "")
        XCTAssertEqual(LineReport.netGone("v=1;use=subnet=1x;net=1"), "v=1;use=subnet=1x;net=0")   // only the key itself
    }
}
