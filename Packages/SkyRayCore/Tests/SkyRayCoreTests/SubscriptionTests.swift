import XCTest
@testable import SkyRayCore

final class SubscriptionTests: XCTestCase {
    func testUserInfoParsesTheApiShape() {
        let info = SubscriptionHeaders.parseUserInfo("upload=0; download=1234567; total=21474836480; expire=1790000000")!
        XCTAssertEqual(info.upload, 0); XCTAssertEqual(info.download, 1234567)
        XCTAssertEqual(info.total, 21474836480); XCTAssertEqual(info.expire, 1790000000)
    }
    func testUserInfoKeepsServerSemanticsForZero() {
        let info = SubscriptionHeaders.parseUserInfo("upload=0; download=0; total=0; expire=0")!
        XCTAssertEqual(info.total, 0); XCTAssertEqual(info.expire, 0)
        XCTAssertEqual(SubscriptionHeaders.daysLeft(expire: 0), Int64.max)
    }
    func testUserInfoToleratesGarbage() {
        XCTAssertNil(SubscriptionHeaders.parseUserInfo(nil))
        XCTAssertNil(SubscriptionHeaders.parseUserInfo(""))
        XCTAssertNil(SubscriptionHeaders.parseUserInfo("nonsense"))
        let partial = SubscriptionHeaders.parseUserInfo("download=5; total=abc; expire=")!
        XCTAssertEqual(partial.download, 5); XCTAssertEqual(partial.total, -1); XCTAssertEqual(partial.expire, -1); XCTAssertEqual(partial.upload, -1)
        XCTAssertEqual(SubscriptionHeaders.parseUserInfo("download=12.7")!.download, 12)
    }
    func testDaysLeftRoundsUpAndNeverGoesNegative() {
        let now: Int64 = 1_700_000_000
        XCTAssertEqual(SubscriptionHeaders.daysLeft(expire: now + 1, now: now), 1)
        XCTAssertEqual(SubscriptionHeaders.daysLeft(expire: now + 86400, now: now), 1)
        XCTAssertEqual(SubscriptionHeaders.daysLeft(expire: now + 86401, now: now), 2)
        XCTAssertEqual(SubscriptionHeaders.daysLeft(expire: now - 5, now: now), 0)
        XCTAssertNil(SubscriptionHeaders.daysLeft(expire: -1, now: now))
    }
    func testHeaderTextDecodesBase64OrPassesPlain() {
        XCTAssertEqual(SubscriptionHeaders.decodeHeaderText("base64:RXRoYVZQTg=="), "EthaVPN")
        XCTAssertEqual(SubscriptionHeaders.decodeHeaderText("base64:2LPZhNin2YU="), "سلام")
        XCTAssertEqual(SubscriptionHeaders.decodeHeaderText("  plain "), "plain")
        XCTAssertNil(SubscriptionHeaders.decodeHeaderText(""))
        XCTAssertNil(SubscriptionHeaders.decodeHeaderText("base64:***"))
        XCTAssertNil(SubscriptionHeaders.decodeHeaderText(nil))
    }
    func testUpdateIntervalIsHoursToMinutesWithAFloor() {
        XCTAssertEqual(SubscriptionHeaders.updateIntervalMinutes("12"), 720)
        XCTAssertEqual(SubscriptionHeaders.updateIntervalMinutes("1"), 60)
        XCTAssertEqual(SubscriptionHeaders.updateIntervalMinutes("3"), 180)
        XCTAssertEqual(SubscriptionHeaders.updateIntervalMinutes("0.1"), Etha.minUpdateMinutes)
        XCTAssertNil(SubscriptionHeaders.updateIntervalMinutes("0"))
        XCTAssertNil(SubscriptionHeaders.updateIntervalMinutes("x"))
        XCTAssertNil(SubscriptionHeaders.updateIntervalMinutes(nil))
        XCTAssertEqual(Etha.defaultUpdateMinutes, 180)
    }
    func testSubLinkRecognition() {
        let host = Etha.subHost
        XCTAssertTrue(EthaLink.isSubLink("https://\(host)/sub/0123456789abcdef"))
        XCTAssertTrue(EthaLink.isSubLink("https://\(host)/sub/0123456789abcdef#EthaVPN"))
        XCTAssertTrue(EthaLink.isSubLink("HTTPS://\(host.uppercased())/sub/0123456789abcdef"))
        XCTAssertFalse(EthaLink.isSubLink("http://\(host)/sub/0123456789abcdef"))
        XCTAssertFalse(EthaLink.isSubLink("https://evil.example/sub/0123456789abcdef"))
        XCTAssertFalse(EthaLink.isSubLink("https://\(host)/sub/"))
        XCTAssertFalse(EthaLink.isSubLink("https://\(host)/sub/abc"))
        XCTAssertFalse(EthaLink.isSubLink("https://\(host)/sub/0123456789abcdef/x"))
        XCTAssertFalse(EthaLink.isSubLink("https://\(host)/dl/"))
        XCTAssertFalse(EthaLink.isSubLink("vless://x"))
        XCTAssertFalse(EthaLink.isSubLink(nil))
        XCTAssertFalse(EthaLink.isSubLink("not a url at all ://"))
    }
    func testExtractsTheLinkFromPastedText() {
        let link = "https://\(Etha.subHost)/sub/0123456789abcdef"
        XCTAssertEqual(EthaLink.extract(from: "🔗 Your link:\n\(link)\n\nTap it."), link)
        XCTAssertEqual(EthaLink.extract(from: "لینک شما: \(link)، بعد وصل شوید."), link)
        XCTAssertEqual(EthaLink.extract(from: link), link)
        // the invisible marks of a right-to-left message around the link (they are not spaces)
        XCTAssertEqual(EthaLink.extract(from: "\u{200F}\(link)\u{200F}"), link)
        XCTAssertEqual(EthaLink.extract(from: "لینک شما:\n\u{2068}\(link)\u{2069}."), link)
        XCTAssertEqual(EthaLink.extract(from: "\(link)\u{200F}."), link)
        XCTAssertNil(EthaLink.extract(from: "nothing here"))
        XCTAssertNil(EthaLink.extract(from: nil))
        XCTAssertEqual(EthaLink.canonical(link + "#EthaVPN"), link)
        XCTAssertEqual(EthaLink.name(of: link + "#My%20Sub"), "My Sub")
        XCTAssertEqual(EthaLink.name(of: link), "EthaVPN")
        XCTAssertEqual(EthaLink.token(of: link + "#x"), "0123456789abcdef")
    }
    // MARK: 4.0.0 — the token alone in place of the link

    func testTheTokenAloneBecomesTheLinkTheAppUses() {
        let code = "0a1b2c3d4e5f60718293a4b5c6d7e8f9"
        let link = "https://fra.skyrayconfig.org/sub/0a1b2c3d4e5f60718293a4b5c6d7e8f9"
        XCTAssertEqual(EthaLink.link(ofCode: code), link)
        XCTAssertEqual(EthaLink.link(ofCode: "  \(code)\n"), link)
        XCTAssertEqual(EthaLink.link(ofCode: code.uppercased()), link)             // typed in capitals: the same token
        XCTAssertEqual(EthaLink.link(ofCode: "`\(code)`"), link)                    // copied with the marks of a code block
        XCTAssertEqual(EthaLink.link(ofCode: "«\(code)»."), link)
        XCTAssertEqual(EthaLink.link(ofCode: "\u{200F}\(code)\u{200F}"), link)     // the direction marks of a right-to-left message
        XCTAssertTrue(EthaLink.isSubLink(EthaLink.link(ofCode: code)))
        XCTAssertEqual(EthaLink.token(of: EthaLink.link(ofCode: code)), code)
        // only the shape the service makes: 32 hexadecimal characters, no more, no fewer, nothing else
        XCTAssertNil(EthaLink.link(ofCode: String(code.dropLast())))
        XCTAssertNil(EthaLink.link(ofCode: code + "0"))
        XCTAssertNil(EthaLink.link(ofCode: "g" + code.dropFirst()))
        XCTAssertNil(EthaLink.link(ofCode: "0a1b2c3d-4e5f-6071-8293-a4b5c6d7e8f9"))   // a UUID is not one
        XCTAssertNil(EthaLink.link(ofCode: "0a1b2c3d 4e5f6071 8293a4b5 c6d7e8f9"))
        XCTAssertNil(EthaLink.link(ofCode: "12345678"))
        XCTAssertNil(EthaLink.link(ofCode: "hello"))
        XCTAssertNil(EthaLink.link(ofCode: ""))
        XCTAssertNil(EthaLink.link(ofCode: nil))
    }

    func testTheTokenIsFoundInPastedTextAndALinkStillIs() {
        let code = "0a1b2c3d4e5f60718293a4b5c6d7e8f9"
        let link = "https://fra.skyrayconfig.org/sub/0a1b2c3d4e5f60718293a4b5c6d7e8f9"
        XCTAssertEqual(EthaLink.extract(from: code), link)
        XCTAssertEqual(EthaLink.extract(from: "کد اشتراک شما:\n\(code)"), link)
        XCTAssertEqual(EthaLink.extract(from: "Your subscription: \(code)."), link)
        XCTAssertEqual(EthaLink.extract(from: "\u{2068}\(code)\u{2069}"), link)
        // a link is taken as before, on every address it was ever handed out on
        XCTAssertEqual(EthaLink.extract(from: link), link)
        XCTAssertEqual(EthaLink.extract(from: "https://www.harlow-systems.org/sub/\(code)"), link)
        XCTAssertEqual(EthaLink.extract(from: "https://fra.mobileiphone.org/sub/\(code)#EthaVPN"), link + "#EthaVPN")
        // what stands first is taken
        let other = "https://fra.skyrayconfig.org/sub/ffffffffffffffffffffffffffffffff"
        XCTAssertEqual(EthaLink.extract(from: "\(other)\n\(code)"), other)
        XCTAssertEqual(EthaLink.extract(from: "\(code)\n\(other)"), link)
        // nothing that only looks like one
        XCTAssertNil(EthaLink.extract(from: "order 0a1b2c3d4e5f60718293a4b5c6d7e8f arrived"))
        XCTAssertNil(EthaLink.extract(from: "https://example.org/sub/\(code)"))
        XCTAssertNil(EthaLink.extract(from: "md5:\(code)"))
        XCTAssertTrue(EthaLink.sameAccount(EthaLink.extract(from: code), "https://fra.mobileiphonez.org/sub/\(code)#x"))
    }

    func testEndedIsPastTheExpiryOrOutOfData() {
        let now: Int64 = 1_800_000_000
        func info(_ expire: Int64, _ total: Int64, _ down: Int64 = 0, _ up: Int64 = 0) -> SubscriptionInfo {
            var i = SubscriptionInfo(); i.expire = expire; i.total = total; i.download = down; i.upload = up; return i
        }
        XCTAssertFalse(SubscriptionHeaders.ended(info(now + 86400, 10_000, 100, 100), now: now))
        XCTAssertTrue(SubscriptionHeaders.ended(info(now - 1, 10_000, 100, 100), now: now))
        XCTAssertTrue(SubscriptionHeaders.ended(info(now + 86400, 10_000, 9_000, 1_000), now: now))    // data used up
        XCTAssertTrue(SubscriptionHeaders.ended(info(now + 86400, 10_000, 20_000, 0), now: now))
        XCTAssertFalse(SubscriptionHeaders.ended(info(0, 0, 5_000_000, 0), now: now))                  // no expiry, unlimited
        XCTAssertFalse(SubscriptionHeaders.ended(info(-1, -1, 0, 0), now: now))                        // the headers never came: not known to have ended
        XCTAssertFalse(SubscriptionHeaders.ended(info(now + 1, 0, 0, 0), now: now))
    }

    func testOldAddressesMoveToTheCurrentOne() {
        let old = "https://fra.mobileiphone.org/sub/0123456789abcdef#EthaVPN"
        let now = "https://fra.skyrayconfig.org/sub/0123456789abcdef#EthaVPN"
        XCTAssertEqual(EthaLink.migratedUrl(old), now)
        XCTAssertEqual(EthaLink.migratedUrl("https://fra.mobileiphonez.org/sub/0123456789abcdef"), "https://fra.skyrayconfig.org/sub/0123456789abcdef")
        XCTAssertNil(EthaLink.migratedUrl("https://fra.skyrayconfig.org/sub/0123456789abcdef"))
        XCTAssertNil(EthaLink.migratedUrl("https://evil.example/sub/0123456789abcdef"))
        XCTAssertNil(EthaLink.migratedUrl("https://fra.mobileiphone.org/dl/"))
        XCTAssertFalse(EthaLink.isSubLink(old))
        XCTAssertEqual(EthaLink.normalized(old), now)
        XCTAssertEqual(EthaLink.normalized(" \(now) "), now)
        XCTAssertNil(EthaLink.normalized("vless://x"))
        XCTAssertEqual(EthaLink.extract(from: "Your link: \(old), tap it."), now)
        XCTAssertTrue(EthaLink.sameAccount(old, "https://fra.skyrayconfig.org/sub/0123456789abcdef#Other"))
        XCTAssertFalse(EthaLink.sameAccount(old, "https://fra.skyrayconfig.org/sub/fedcba9876543210"))
        XCTAssertFalse(EthaLink.sameAccount(nil, old))
        XCTAssertFalse(EthaLink.sameAccount(old, nil))
    }
    func testHopLinksMoveToTheCurrentAddressToo() {
        XCTAssertEqual(EthaLink.migratedUrl("https://www.harlow-systems.org/sub/0123456789abcdef"), "https://fra.skyrayconfig.org/sub/0123456789abcdef")
        XCTAssertEqual(EthaLink.normalized("https://harlow-systems.org/sub/0123456789abcdef#N"), "https://fra.skyrayconfig.org/sub/0123456789abcdef#N")
        XCTAssertEqual(EthaLink.extract(from: "لینک: https://www.harlow-systems.org/sub/0123456789abcdef ."), "https://fra.skyrayconfig.org/sub/0123456789abcdef")
        XCTAssertFalse(EthaLink.isSubLink("https://www.harlow-systems.org/sub/0123456789abcdef"))   // ours, but never used as it is
        XCTAssertTrue(EthaLink.sameAccount("https://www.harlow-systems.org/sub/0123456789abcdef", "https://fra.skyrayconfig.org/sub/0123456789abcdef#X"))
    }

    func testOldAppFilesYieldTheLink() {
        let profiles = #"[{"name":"EthaVPN-WS-cdn-CleanIP1-443","outboundJSON":"{}","shareLink":"vless://x","subscriptionURL":"https://fra.mobileiphone.org/sub/0123456789abcdef"}]"#
        XCTAssertEqual(OldAppFiles.firstLink(in: Data(profiles.utf8)), "https://fra.skyrayconfig.org/sub/0123456789abcdef")
        let subs = #"[{"url":"https://fra.skyrayconfig.org/sub/0123456789abcdef","title":"Reza","lastUpdated":"2026-09-30T00:00:00Z"}]"#
        XCTAssertEqual(OldAppFiles.firstLink(in: Data(subs.utf8)), "https://fra.skyrayconfig.org/sub/0123456789abcdef")
        XCTAssertNil(OldAppFiles.firstLink(in: Data(#"[{"url":"https://other.example/sub/0123456789abcdef"}]"#.utf8)))
        XCTAssertNil(OldAppFiles.firstLink(in: Data("not json".utf8)))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skyray-old-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertNil(OldAppFiles.link(inContainer: dir))
        try? Data(profiles.utf8).write(to: dir.appendingPathComponent("profiles.json"))
        XCTAssertEqual(OldAppFiles.link(inContainer: dir), "https://fra.skyrayconfig.org/sub/0123456789abcdef")
        try? FileManager.default.removeItem(at: dir)
    }
    func testApplyHeadersFillsTheInfoAndLeavesItAloneOtherwise() {
        var info = SubscriptionInfo()
        XCTAssertFalse(SubscriptionHeaders.apply(["content-type": "text/plain"], to: &info))
        XCTAssertEqual(info.total, -1); XCTAssertNil(info.infoUpdated)
        let headers = [
            "subscription-userinfo": "upload=0; download=100; total=0; expire=0",
            "profile-title": "base64:UmV6YQ==",
            "announce": "base64:2LPZhNin2YU=",
            "support-url": "https://t.me/freeandsecurevpn",
            "profile-web-page-url": "https://x/sub/0123456789abcdef",
            "profile-update-interval": "12",
        ]
        XCTAssertTrue(SubscriptionHeaders.apply(headers, to: &info))
        XCTAssertEqual(info.download, 100); XCTAssertEqual(info.total, 0); XCTAssertEqual(info.expire, 0)
        XCTAssertEqual(info.profileTitle, "Reza"); XCTAssertEqual(info.announce, "سلام")
        XCTAssertEqual(info.supportURL, "https://t.me/freeandsecurevpn"); XCTAssertEqual(info.webPageURL, "https://x/sub/0123456789abcdef")
        XCTAssertEqual(info.updateIntervalMinutes, 720); XCTAssertNotNil(info.infoUpdated)
        XCTAssertNil(info.linkHops)
        SubscriptionHeaders.apply(["x-etha-link-hops": "www.harlow-systems.org=185.83.210.148, bad"], to: &info)
        XCTAssertEqual(info.linkHops, "www.harlow-systems.org=185.83.210.148")
        SubscriptionHeaders.apply(["x-etha-link-hops": "garbage"], to: &info)
        XCTAssertEqual(info.linkHops, "www.harlow-systems.org=185.83.210.148")   // nothing valid: the last good value stays
        SubscriptionHeaders.apply(["announce": ""], to: &info)
        XCTAssertNil(info.announce)
        SubscriptionHeaders.apply(["subscription-userinfo": "garbage"], to: &info)
        XCTAssertEqual(info.download, 100)
    }
    func testBase64DecoderHandlesPaddingAndUrlAlphabet() {
        XCTAssertEqual(Base64Lenient.decodeString("aGVsbG8="), "hello")
        XCTAssertEqual(Base64Lenient.decodeString("aGVsbG8"), "hello")
        XCTAssertEqual(Base64Lenient.decodeString("aGVs\nbG8="), "hello")
        XCTAssertEqual(Base64Lenient.decodeString("aGVsbG8_LQ"), "hello?-")
        XCTAssertNil(Base64Lenient.decode("!!"))
        XCTAssertNil(Base64Lenient.decode(""))
    }
    func testStaleWhenNeverFetchedOrOlderThanAnHour() {
        let now = Date(timeIntervalSince1970: 10_000_000)
        XCTAssertTrue(SubscriptionHeaders.isStale(nil, now: now))
        XCTAssertTrue(SubscriptionHeaders.isStale(Date(timeIntervalSince1970: 0), now: now))
        XCTAssertTrue(SubscriptionHeaders.isStale(now.addingTimeInterval(-3600), now: now))
        XCTAssertFalse(SubscriptionHeaders.isStale(now.addingTimeInterval(-3599.999), now: now))
        XCTAssertFalse(SubscriptionHeaders.isStale(now, now: now))
    }
    func testQuotaTextDropsTheDecimalOfAWholeNumber() {
        let gb: Int64 = 1 << 30
        XCTAssertEqual(SubscriptionHeaders.quotaText(bytes: 120 * gb), "120 GB")
        XCTAssertEqual(SubscriptionHeaders.quotaText(bytes: Int64(70.2 * Double(gb))), "70.2 GB")
        XCTAssertEqual(SubscriptionHeaders.quotaText(bytes: 120 * gb - 1), "120 GB")     // 119.99… reads 120, never 120.0
        XCTAssertEqual(SubscriptionHeaders.quotaText(bytes: gb), "1 GB")
        XCTAssertEqual(SubscriptionHeaders.quotaText(bytes: gb + gb / 2), "1.5 GB")
        XCTAssertEqual(SubscriptionHeaders.quotaText(bytes: 214_748_365), "205 MB")     // the trial's 0.2 GB
        XCTAssertEqual(SubscriptionHeaders.quotaText(bytes: 512 * 1024), "512 KB")
    }
}
