import Foundation
import CryptoKit
import SkyRayCore
import SkyRayXray

/// Fetches the customer's link, reads the headers, turns every vless line into an Xray outbound (libXray,
/// in this process) and writes the snapshot the tunnel reads.
///
/// Compiled into both targets since 3.1.0 (Shared/): the app fetches as before, and the tunnel fetches by itself while no
/// line answers and the app is not on screen (`insideTunnel`; PacketTunnelProvider.tunnelFetch) — until 3.0.2 a cut iPhone
/// waited for its owner to open the app. One code for both, so the order of the ways below is one order. What only the app
/// can do (this phone's code from the Keychain, the background refresh, the words for an error) is in the app's own
/// extension of this type (SkyRay/Model/SubscriptionImporter+App.swift).
///
/// The link is fetched three ways at once (the operator's order of 2026-10-29): Encrypted Client Hello on the phone's
/// own network and through the running tunnel start together, the link hop inside Iran (the core's plain fetch, the
/// hop's name not listed, dialled at its address) after a head start for ECH — at once on a network where the hop
/// answered first last time. The first server answer wins, whatever it said. Only when nobody answered on any of
/// them is the link fetched once more as before 1.3.6, by name without ECH — the operator's last resort — through the core
/// like every other way (2.1), so the certificate and the box's signature are checked the same.
/// What Auto measured rides on every way as the header X-Etha-Lines (TunnelState.lineReport, LineReport).
struct SubscriptionImporter {
    let store: SkyRayStore

    enum FetchError: Error {
        case network
        case expired
        case unknownLink
        case emptyBody
        case noLines
        case http(Int)
        case devices(limit: Int, active: Int)   // the device limit's signed 403 (3.0.0): this subscription is on more phones than allowed
    }

    /// The phone's model for the operator's device card (X-Etha-Model): the machine name, nothing that names the person.
    static var deviceModel: String {
        var s = utsname(); uname(&s)
        let m = withUnsafePointer(to: &s.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
        return String(m.prefix(48))
    }

    /// After a subscription was stored: the app asks iOS for its next background refresh here (installAppHooks); the tunnel
    /// leaves it empty.
    static var afterStore: ((SubscriptionInfo) -> Void)?

    /// The report a fetch carried has reached the box (3.1.0): inside the tunnel the provider clears it on its own queue — the
    /// engine writes the same file from there, and two threads rewriting it would lose one of the two; the app leaves this
    /// empty and clears it here.
    static var reportSpent: ((String) -> Void)?

    /// The OS version for X-Etha-OS, read without UIKit (the background fetch runs off the main thread).
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
    }

    static var userAgent: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return Etha.userAgent(version: version)
    }

    /// One way to the server: when it starts, what it asks the core, and whether it is the plain one (the hop).
    struct Way {
        let name: String
        let kind: String          // ech | tunnel | hop: what is remembered per network
        let startAfterMs: Int64
        let request: EchFetchRequest
        /// The server answered on this way — any status (the hop answers plain, the ECH ways with ECH accepted).
        func answered(_ r: EchFetchResult) -> Bool { kind == "hop" ? r.plainAnswered : r.answered }
    }

    /// "cell", "wifi" or "other": the network the phone is on, for remembering which way answered first there.
    static func networkSignature() -> String {
        guard let name = NetworkInterfaces.physical() else { return "other" }
        if name.hasPrefix("pdp_ip") { return "cell" }
        if name.hasPrefix("en") { return "wifi" }
        return "other"
    }

    /// The ways of a fetch, in the order they start. tunnelUp: the ECH way through the tunnel exists only then.
    /// tunnelWay: false inside the tunnel's own process (3.1.0) — its sockets leave by the phone's own network whatever they
    /// ask, so there is no second way to try (and the tunnel it would go through is the one that does not carry).
    /// physical: the interface the app's ways are bound to while the tunnel is up; nil inside the tunnel's own process, whose
    /// sockets leave by the phone's own network without being told (a binding there adds only the chance of naming the wrong
    /// interface). maxBody: the largest answer taken (the tunnel names one: Etha.tunnelMaxBody; 0: the core's own).
    static func ways(url: String, token: String?, stored: [String], hops: [LinkHop], tunnelUp: Bool, physical: String?,
                     headers: [String: String], hopHeadStartMs: Int64, userAgent: String, tunnelWay: Bool = true, maxBody: Int64 = 0) -> [Way] {
        var out: [Way] = []
        func bounded(_ r: EchFetchRequest) -> EchFetchRequest { var r = r; r.maxBody = maxBody; return r }
        // While our tunnel is up the app's own traffic runs through it: this way is bound to the phone's own interface.
        out.append(Way(name: "ECH on the phone's network", kind: "ech", startAfterMs: 0,
                       request: bounded(EchFetch.request(url: url, stored: stored, userAgent: userAgent, interface: tunnelUp ? (physical ?? "") : "",
                                                         timeoutMs: EchFetch.timeoutMs, headers: headers))))
        if tunnelUp, tunnelWay {
            out.append(Way(name: "ECH through the tunnel", kind: "tunnel", startAfterMs: 0,
                           request: bounded(EchFetch.request(url: url, stored: stored, userAgent: userAgent, interface: "",
                                                             timeoutMs: EchFetch.secondWayTimeoutMs, headers: headers))))
        }
        if let token = token {
            for hop in hops {
                out.append(Way(name: "the hop \(hop.host)", kind: "hop", startAfterMs: hopHeadStartMs,
                               request: bounded(EchFetch.hopRequest(token: token, hop: hop, userAgent: userAgent,
                                                                    interface: tunnelUp ? (physical ?? "") : "", headers: headers))))
            }
        }
        return out
    }

    func fetch(_ link: String) async throws -> (info: SubscriptionInfo, links: [String]) {
        let url = EthaLink.canonical(link)
        guard URL(string: url) != nil else { throw FetchError.unknownLink }
        let snapshot = store.loadSnapshot()
        let stored = EchFetch.storedAddresses(lines: snapshot?.lines ?? [], selectedLineId: store.selection.selectedLineId)
        let tunnelUp = insideTunnel || NetworkInterfaces.tunnelIsUp()
        let state = store.tunnelState
        let storedReport = state.lineReport ?? ""                                    // as the engine left it: what "spent" is compared with
        let report = LineReport.withVpn(storedReport, vpnUp: tunnelUp)              // 3.0.2: with whether the VPN is on at this fetch
        var headers: [String: String] = report.isEmpty ? [:] : [Etha.linesHeader: report]
        if tunnelUp, let mem = LineReport.memory(now: state.footprintMB, peak: state.peakMB, fetches: state.tunnelFetches, skips: state.fetchSkips) { headers[Etha.memHeader] = mem }   // 3.1.0: the tunnel's memory, for the operator
        if let code = deviceCode { headers[Etha.deviceHeader] = code }   // this phone as a code, on every way of the fetch (2.1.2)
        if let want = store.exitWant { headers[Etha.exitSetHeader] = want }   // the Servers box (3.0.0): this phone's choice, until the box confirms it
        headers[Etha.modelHeader] = Self.deviceModel                           // the operator's device card: the phone's model and OS version
        headers[Etha.osHeader] = "iOS " + Self.osVersion
        let network = Self.networkSignature()
        let known = EchFetch.parseHops(snapshot?.info.linkHops)
        let physical = insideTunnel ? nil : NetworkInterfaces.physical()
        let maxBody: Int64 = insideTunnel ? Etha.tunnelMaxBody : 0
        let ways = Self.ways(url: url, token: EthaLink.token(of: url), stored: stored, hops: known.isEmpty ? Etha.linkHops : known,
                             tunnelUp: tunnelUp, physical: physical, headers: headers,
                             hopHeadStartMs: EchFetch.hopHeadStartMs(rememberedWay: store.fetchWay(on: network)), userAgent: Self.userAgent,
                             tunnelWay: !insideTunnel, maxBody: maxBody)
        if let winner = await Self.race(ways, heldSignedAt: store.lastSignedAt) {
            let (way, result) = winner
            AppLog.info("fetch: \(way.name) answered first via \(result.address) (key: \(result.keySource)), status \(result.status), signed \(result.signed.isEmpty ? "-" : result.signed)\(result.stale() ? " (stale, nothing fresher came)" : ""); network \(network)")
            store.rememberFetchWay(way.kind, on: network)
            if result.signedAt > 0 { store.lastSignedAt = max(store.lastSignedAt ?? 0, result.heldSignedAt()) }
            // the report is spent only when the box took it — its own signed word came back — and could file it under this phone's
            // network: a fetch that won through the tunnel reaches the box from its own address and is filed as "through the tunnel"
            // (the box ignores it for the ranking). Until 3.0.2 the comparison was made with the text as sent (`;on=1` and all),
            // which the stored report never equals: no report was ever spent, and the same one rode every fetch.
            if result.signedWord, way.kind != "tunnel" { spend(storedReport) }
            return try Self.read(status: result.status, headers: result.headers, body: Data(result.body.utf8))
        }
        // Nobody answered on any of those ways: the last resort, the link fetched by name without ECH as every version
        // before 1.3.6 did — through the core like every other way (2.1), so the certificate and the box's signature are
        // checked the same; an answer signed before the one held is refused here too.
        AppLog.warn("fetch: ECH and the hop got no answer, fetching by name without ECH (the last resort)")
        var plainRequest = EchFetchRequest(url: url, addresses: [], pinnedAddresses: [], resolvers: [], lookupName: "", pinnedKey: "",
                                           userAgent: Self.userAgent, timeoutMs: EchFetch.timeoutMs,
                                           interface: tunnelUp ? (physical ?? "") : "", plain: true, headers: headers)
        plainRequest.maxBody = maxBody
        guard let plain = await Self.run(plainRequest), plain.plainAnswered else {
            AppLog.warn("fetch: by name without ECH: nothing")
            throw FetchError.network
        }
        if let held = store.lastSignedAt, plain.signedAt > 0, plain.signedAt < held {
            AppLog.warn("fetch: by name without ECH: signed before the one held (\(plain.signedAt) < \(held)): not taken")
            throw FetchError.network
        }
        if plain.tooOld() {
            AppLog.warn("fetch: by name without ECH: signed \(Int64(Date().timeIntervalSince1970) - plain.signedAt) s ago: refused")
            throw FetchError.network
        }
        AppLog.info("fetch: by name without ECH via \(plain.address), status \(plain.status), signed \(plain.signed.isEmpty ? "-" : plain.signed)")
        if plain.signedAt > 0 { store.lastSignedAt = max(store.lastSignedAt ?? 0, plain.heldSignedAt()) }
        if plain.signedWord { spend(storedReport) }
        return try Self.read(status: plain.status, headers: plain.headers, body: Data(plain.body.utf8))
    }

    /// The report this fetch carried has reached the box: it is not sent again (the engine then drops the pulls it carried).
    private func spend(_ storedReport: String) {
        guard !storedReport.isEmpty else { return }
        if let hook = Self.reportSpent { hook(storedReport); return }
        guard store.tunnelState.lineReport == storedReport else { return }   // the engine has written a newer one meanwhile: nothing to clear, nothing to write
        store.updateTunnelState { if $0.lineReport == storedReport { $0.lineReport = nil } }
    }

    /// The server's answer as the app reads it: the subscription, or what is wrong with the link.
    private static func read(status: Int, headers: [String: String], body: Data) throws -> (info: SubscriptionInfo, links: [String]) {
        switch status {
        case 200: break
        case 403:
            if let d = Exits.devicesRefusal(String(decoding: body, as: UTF8.self)) { throw FetchError.devices(limit: d.limit, active: d.active) }   // the device limit (3.0.0)
            throw FetchError.expired
        case 404: throw FetchError.unknownLink
        default: throw FetchError.http(status)
        }
        var info = SubscriptionInfo()
        SubscriptionHeaders.apply(headers, to: &info)
        let links = SubscriptionBody.decode(body)
        if links.isEmpty { throw FetchError.emptyBody }
        return (info, links)
    }


    /// Every way started at its time. The first way whose answer is the box's own word — a signed 200 or 403 — and fresh wins,
    /// and the caller has it at once: the other ways run out on their own (the core's call cannot be cut short) and their
    /// answers are dropped. Until 3.0.2 this waited for every way to end — on a network where ECH gets no answer and the hop
    /// answers in two seconds the lines were stored twelve to twenty seconds late. What wins, what is kept aside and what is
    /// never taken: FetchRace (pure, tested). nil when nobody answered.
    static func race(_ ways: [Way], heldSignedAt: Int64?, now: Int64 = Int64(Date().timeIntervalSince1970)) async -> (Way, EchFetchResult)? {
        if ways.isEmpty { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<(Way, EchFetchResult)?, Never>) in
            let judge = FetchRace<Way>(ways: ways.count, heldSignedAt: heldSignedAt, now: now) { decision in
                continuation.resume(returning: decision.map { ($0.way, $0.result) })
            }
            for way in ways {
                Task.detached(priority: .userInitiated) {
                    if way.startAfterMs > 0 { try? await Task.sleep(nanoseconds: UInt64(way.startAfterMs) * 1_000_000) }
                    if judge.decided { judge.take(way, nil, answered: false); return }   // decided meanwhile: this way need not start
                    let result = await run(way.request)
                    let answered = result.map { way.answered($0) } ?? false
                    switch judge.take(way, result, answered: answered) {
                    case .nothing: AppLog.warn("fetch: \(way.name) gave nothing: \(result?.failure ?? "no result from the core")")
                    case .other: AppLog.warn("fetch: \(way.name) answered \(result?.status ?? 0) without the box's word: kept aside")
                    case .older: AppLog.warn("fetch: \(way.name) answered with a subscription signed before the one held: not taken")
                    case .tooOld: AppLog.warn("fetch: \(way.name) answered with a subscription signed too long ago: refused")
                    case .stale: AppLog.warn("fetch: \(way.name) answered with a subscription signed more than an hour ago: kept aside")
                    case .winner, .late: break
                    }
                }
            }
        }
    }

    /// The core's fetch blocks until its answer or its timeout: off the main thread.
    private static func run(_ request: EchFetchRequest) async -> EchFetchResult? {
        guard let json = request.json() else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: EchFetchResult.parse(LibXrayBridge.fetchSubscriptionEch(json)))
            }
        }
    }

    /// vless links → Line values with their Xray outbound JSON. libXray is blocking: off the main thread.
    func buildLines(_ links: [String]) async -> [Line] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var out: [Line] = []
                for (index, link) in links.enumerated() {
                    guard let outbound = try? LibXrayBridge.convertShareLinks(link).first,
                          let data = try? JSONSerialization.data(withJSONObject: outbound),
                          let json = String(data: data, encoding: .utf8) else { continue }
                    let remark = Self.remark(of: link)
                    let parsed = LineName.parse(remark)
                    out.append(Line(id: Self.lineId(link), link: link, remark: remark, transport: parsed?.transport,
                                    endpointLabel: parsed?.label, port: parsed?.port, order: index, outboundJSON: json))
                }
                continuation.resume(returning: out)
            }
        }
    }

    static func remark(of link: String) -> String {
        guard let hash = link.firstIndex(of: "#") else { return "line" }
        let fragment = String(link[link.index(after: hash)...])
        let name = (fragment.removingPercentEncoding ?? fragment).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "line" : name
    }

    /// Stable across refreshes: the link without its remark, hashed.
    static func lineId(_ link: String) -> String {
        let base = link.firstIndex(of: "#").map { String(link[..<$0]) } ?? link
        let digest = SHA256.hash(data: Data(base.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// This phone as a code for the box (DeviceCode, 2.1.2): set by the app on the main actor, sent on every fetch of our link.
    var deviceCode: String?

    /// The fetch is made by the tunnel's own process (3.1.0): the VPN is on by definition, and there is no way "through the tunnel".
    var insideTunnel = false

    /// The box's own word that the subscription ended (a signed 403, 2.1.2): the stored info says so at once — the expiry set to the
    /// past; a renewal's fetch sets it right (the same link) — so the account card reads «Expired», and the app tells the tunnel.
    private func noteExpired() {
        guard var snapshot = store.loadSnapshot() else { return }
        snapshot.info.expire = Int64(Date().timeIntervalSince1970) - 1
        snapshot.info.infoUpdated = Date()
        store.saveSnapshot(snapshot)
        store.lastRefreshAttempt = Date()
    }

    @discardableResult
    func fetchAndStore(link: String) async throws -> SubscriptionSnapshot {
        if let stored = store.loadSnapshot()?.url, EthaLink.token(of: EthaLink.canonical(link)) != EthaLink.token(of: stored) { store.exitWant = nil; store.exitMeasured = [:] }   // another account starts at Auto (3.0.0)
        let carried = store.exitWant   // the pending choice this fetch carries: its answer settles it, confirmed or not
        let held = store.loadSnapshot()   // what the phone held before this answer: its link and the box's last word of its country (3.0.1)
        let fetched: (info: SubscriptionInfo, links: [String])
        do {
            fetched = try await fetch(link)
        } catch FetchError.expired {
            if let stored = store.loadSnapshot()?.url, EthaLink.token(of: EthaLink.canonical(link)) == EthaLink.token(of: stored) { noteExpired() }   // the stored account's own link, not a stranger's pasted one
            throw FetchError.expired
        }
        let (info, links) = fetched
        try Task.checkCancellation()                             // the tunnel was stopped meanwhile (or the account deleted): nothing is stored
        let lines = await buildLines(links)
        guard !lines.isEmpty else { throw FetchError.noLines }
        try Task.checkCancellation()
        let name = EthaLink.name(of: link)
        let snapshot = SubscriptionSnapshot(url: EthaLink.canonical(link), name: name, fetchedAt: Date(), info: info, lines: lines)
        store.saveSnapshot(snapshot)
        if let carried = carried, store.exitWant == carried { store.exitWant = nil }   // the fetch that carried the choice is answered: the box's word stands, confirmed or not (3.0.0)
        // the running tunnel holds the set it started with: a different set has to reach it (AppModel tells it: .reload for the customer's own act, .linesCame for a fetch of the app's own — 4.0.0)
        let fingerprint = LineReport.fingerprint(lines)
        let otherLines = store.linesFingerprint.map { $0 != fingerprint } ?? false
        // 3.0.1: the box moved this phone to another country — its own choice, the panel, or back to Auto when a country was turned off.
        // What is open stays on the country it was opened through (a page reloaded on its kept connection showed the old country's
        // address for as long as that connection lived). 3.0.2: the tunnel is told to drop what is open (exitMoved → .reloadCut) —
        // 3.0.1's plain reload restarted Xray alone, which lets open connections run on, and changed nothing.
        let moved = held.map { EthaLink.token(of: $0.url) == EthaLink.token(of: snapshot.url) && Exits.moved(from: $0.info.exit, to: info.exit) } ?? false
        // 4.0.0: the "at once" word is written before the "changed" word. The app and the tunnel both read the two: a reader in the
        // other process between the two writes must not take another country — dropped and reloaded at once — for other lines,
        // which now wait for a quiet moment
        if moved { store.exitMoved = true }
        if otherLines || moved { store.linesChanged = true }
        store.linesFingerprint = fingerprint
        store.updateSelection { selection in
            let ids = Set(lines.map { $0.id })
            selection.results = selection.results.filter { ids.contains($0.key) }
            if let selected = selection.selectedLineId, !ids.contains(selected) {
                selection.selectedLineId = nil
                selection.pinned = false
            }
        }
        store.lastRefreshAttempt = Date()
        Self.afterStore?(info)
        return snapshot
    }

    /// Refetches the stored subscription; failures keep the current servers.
    @discardableResult
    func refresh() async throws -> SubscriptionSnapshot {
        guard let current = store.loadSnapshot() else { throw FetchError.unknownLink }
        let base = EthaLink.migratedUrl(current.url) ?? current.url   // a snapshot from before the address moved
        let link = current.name == Etha.subName ? base : base + "#" + (current.name.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? current.name)
        return try await fetchAndStore(link: link)
    }
}
