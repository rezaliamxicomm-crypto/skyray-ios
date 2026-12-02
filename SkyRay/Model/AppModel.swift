import Foundation
import Combine
import NetworkExtension
import StoreKit
import UIKit
import SkyRayCore

struct BannerMessage: Equatable {
    enum Kind { case ok, error, info }
    let text: String
    let kind: Kind
    let id = UUID()
}

/// The one state object of the app: the subscription, the tunnel's status and the actions the screens trigger.
/// Mirrors the Android HomeActivity's logic. No line is named anywhere (2.0.0): the customer sees the latency of the
/// line in use, "Test latency" and "Refresh"; the names and every test go to the box (LineReport → the panel).
@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable { case idle, finding, connecting, disconnecting }
    enum ImportSource: String { case paste, clipboard, qr, link }

    @Published private(set) var snapshot: SubscriptionSnapshot?
    @Published private(set) var selection = Selection()
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var tunnel: TunnelReply?
    @Published private(set) var refreshing = false
    @Published private(set) var declarationAccepted = false
    /// The extension's measurements of the lines through the running core (TunnelState.results), while the tunnel is up.
    @Published private(set) var tunnelResults: [String: Int64] = [:]
    /// Test latency is running: the button is busy, the chip says so.
    @Published private(set) var testing = false
    /// Auto found no line answering, as the screen says it: the Searching state. 4.0.0: said once the search has lasted or the
    /// link has answered and no line did (TunnelReply.searchSaid) — most searches are the phone's own network for a few
    /// seconds, and saying each of them made the app look as if it kept connecting and disconnecting.
    @Published private(set) var searching = false
    /// …and as the tunnel has it, at once (TunnelReply.searching): the app's own fetches while searching, the wait for the
    /// first latency and the country's watch follow this one.
    private var tunnelSearching = false
    /// The box said the subscription ended (the extension's state, 2.1.2): Expired, and Renew is the way.
    @Published private(set) var expired = false
    /// The line in use's last time (ms, -1 failed, 0 none yet) and when it was measured.
    @Published private(set) var latencyMs: Int64 = 0
    @Published private(set) var latencyAt: Date?
    /// The string under the buttons after a test (a key of Localizable), nil = none.
    @Published private(set) var outcomeKey: String?
    @Published var banner: BannerMessage?
    // The Servers box (3.0.0): the countries the box offers (X-Etha-Exits), this phone's choice, the measured latencies, the chosen one's state
    @Published private(set) var exits: [Exit] = []
    @Published private(set) var exitShown = ""
    @Published private(set) var exitMeasured: [String: Int64] = [:]
    @Published private(set) var exitDown = false
    @Published private(set) var measuringExits = false
    @Published var showServers = false
    @Published var devicesLimit: DevicesLimit?
    @Published private(set) var updateDue = false
    @Published private(set) var updateAvailable = false   // 3.1.0: the App Store carries a newer version (X-Etha-App-Latest): the Update button
    struct DevicesLimit: Equatable, Identifiable { let limit: Int; let active: Int; var id: String { "\(limit)/\(active)" } }
    private var exitFails = 0
    private var exitWaitUntil: Date?
    private var exitWatchedAt: Date?
    private var sendingChoice = false

    let store: SkyRayStore
    let vpn: VPNController
    private let importer: SubscriptionImporter
    private var cancellables: Set<AnyCancellable> = []
    private var clipboardTried: String?
    private var launched = false
    private var rateOnLatency = false         // the customer just connected by hand: the first time that lands decides the rating ask
    private var searchFetch = SearchFetch()            // 3.1.0: when the app fetches again while the tunnel is searching (the same rule as the tunnel's own)
    private var lastFetchAnswered = true               // the last quiet fetch: the box answered (its lines or its own word) — not: no way reached it
    private var lastFailoverSeen: Date?
    private var lastFailoverFetchAt: Date?

    init(store: SkyRayStore = .appGroup()) {
        self.store = store
        self.vpn = VPNController()
        self.importer = SubscriptionImporter(store: store,
                                             deviceCode: SubscriptionImporter.phoneCode())   // this phone as a code (2.1.2), kept in the Keychain (3.0.0): a reinstall is the same phone
        AppLog.shared = RingLog(url: store.appLogURL)
        reload()
        vpn.$status
            .removeDuplicates()
            .sink { [weak self] status in
                Task { @MainActor [weak self] in self?.statusChanged(status) }
            }
            .store(in: &cancellables)
    }

    // MARK: state

    func reload() {
        snapshot = store.loadSnapshot()
        selection = store.selection
        declarationAccepted = store.declarationAccepted
        tunnelResults = store.tunnelState.results ?? [:]
        exits = Exits.parse(snapshot?.info.exits)
        exitShown = store.exitWant.map { $0 == "auto" ? "" : $0 } ?? (snapshot?.info.exit ?? "")
        exitMeasured = store.exitMeasured
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        updateDue = Exits.minVersion(snapshot?.info.appMin).map { Exits.isBelow(version, min: $0) } ?? false
        updateAvailable = Exits.updateOffered(version: version, latest: snapshot?.info.appLatest, min: snapshot?.info.appMin)
    }

    var exitName: String { exits.first { $0.code == exitShown }?.name ?? "" }
    var exitsOffered: [Exit] { exits.filter { $0.state != "off" } }
    var exitFlag: String { exits.first { $0.code == exitShown }.map { Exits.flag($0.country) } ?? "\u{1F310}" }

    private func refreshTunnelResults() { tunnelResults = store.tunnelState.results ?? [:] }

    /// The lines' last measurements: the extension's while the tunnel is up and it has some, else the app's own test.
    private var results: [String: Int64] { vpn.isActive && !tunnelResults.isEmpty ? tunnelResults : selection.results }
    private func delay(of id: String) -> Int64 { results[id] ?? 0 }
    private var candidates: [AutoSelect.Candidate] { lines.map { AutoSelect.Candidate(id: $0.id, delayMs: delay(of: $0.id), order: $0.order) } }

    var lines: [Line] { snapshot?.lines ?? [] }
    var hasSubscription: Bool { !(snapshot?.lines.isEmpty ?? true) }
    /// The stored subscription is past its expiry or out of data (4.0.0: the clipboard is looked at again then).
    var subscriptionEnded: Bool { snapshot.map { SubscriptionHeaders.ended($0.info) } ?? false }
    var isConnected: Bool { vpn.status == .connected }
    /// The tunnel is up or coming up (connected, connecting, reasserting during a reload): what the update gate takes its form
    /// from (3.1.1) — "connected" alone reads false through every reload and would offer Connect into a tunnel that runs.
    var vpnActive: Bool { vpn.isActive }
    /// The VPN's state has been read from the system (3.1.1): until then it reads "not configured", and the update gate waits.
    @Published private(set) var vpnLoaded = false

    var stateText: String {
        switch phase {
        case .finding: return L("state.finding")
        case .connecting: return L("state.connecting")
        case .disconnecting: return L("state.disconnecting")
        case .idle: break
        }
        switch vpn.status {
        // Connected the moment the tunnel is up: traffic flows. The chip under it says "Connecting…" until the first
        // measurement is in (the operator's wording), then the number — or "no answer yet" when the line in use failed its
        // probe (2.0.2 kept saying Connecting… in that case, which read as nothing happening).
        case .connected: return L(expired ? "state.expired" : searching ? "state.searching" : exitDown ? "state.notconnected" : "state.connected")   // exitDown: the chosen country does not answer (3.0.0); a dead line says Searching first
        case .connecting, .reasserting: return L("state.connecting")
        case .disconnecting: return L("state.disconnecting")
        default: return L("state.notconnected")
        }
    }

    var busy: Bool { phase != .idle }

    /// Under the buttons: what to do while no line answers, else what the last test did; nil = nothing.
    var outcomeText: String? {
        if isConnected, expired { return L("expired.hint") }   // the box's word that the subscription ended (2.1.2)
        if isConnected, searching { return L(tunnel?.outage == true ? "lines.blocked" : "searching.hint") }   // the box's word when every phone of the network fails
        if isConnected, exitDown { return L("exit.down.hint") }   // the chosen country does not answer (3.0.0)
        return outcomeKey.map { L($0) }
    }

    /// The chip's age: "just now" under a minute, else the system's relative wording.
    func ago(_ at: Date?) -> String {
        guard let at = at, Date().timeIntervalSince(at) >= 60 else { return L("just.now") }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: at, relativeTo: Date())
    }

    func acceptDeclaration() {
        store.declarationAccepted = true
        declarationAccepted = true
    }

    // MARK: lifecycle

    func onLaunch() async {
        guard !launched else { return }
        launched = true
        // The declaration screen is no longer shown (Apple's review, 2026-10-29): count it as accepted, so the
        // first-open imports below run as before. acceptDeclaration() and the flag stay for the day it returns.
        if !store.declarationAccepted { acceptDeclaration() }
        // A line pinned by hand in 1.3.x would have no screen to unpin it now: nobody is pinned in 2.0.0.
        if store.selection.pinned { store.updateSelection { $0.pinned = false }; AppLog.info("launch: back to Auto") }
        await vpn.load()
        vpnLoaded = true
        await onActive()
        await DevTools.applyLaunchArguments(model: self)
    }

    func onActive() async {
        reload()
        if declarationAccepted, !hasSubscription, store.deletedLink == nil {
            await OldAppImport.attempt(model: self)
        }
        // 4.0.0: a phone whose subscription has ended looks too — the next one's is taken as on a new phone, and takes its place
        if declarationAccepted, !hasSubscription || subscriptionEnded {
            if await ClipboardImport.attempt(model: self) == false {
                try? await Task.sleep(nanoseconds: 400_000_000)
                _ = await ClipboardImport.attempt(model: self)
            }
        }
        if let s = snapshot, SubscriptionHeaders.isStale(s.fetchedAt) || SubscriptionHeaders.daysLeft(expire: s.info.expire) == 0 {   // an ended card is refreshed on every open: a renewal is the same link (2.1.2)
            await refreshQuietly(reason: "stale on open")
        }
        await pollStatus()
        DevTools.mirrorLogs(from: store)
    }

    private func statusChanged(_ status: NEVPNStatus) {
        switch status {
        case .connected:
            rateOnLatency = phase == .connecting && !updateDue   // the customer's own Connect, not the state found on opening or a reconnect by the system — and no rating ask over the update gate
            phase = .idle
            Task {
                await self.pollStatus()
                DevTools.mirrorLogs(from: self.store)
                await self.pollUntilFirstLatency()
            }
        case .disconnected, .invalid:
            if phase == .connecting || phase == .disconnecting { phase = .idle }
            tunnel = nil
            searching = false; tunnelSearching = false; testing = false; latencyMs = 0; latencyAt = nil; outcomeKey = nil
            exitDown = false; exitFails = 0; exitWatchedAt = nil   // the red state belongs to a connection; the next one is judged afresh
        default:
            break
        }
    }

    /// Right after the tunnel comes up the extension measures every line (one to five seconds): ask every two seconds
    /// until the first time is in, up to 20 s, so the number follows the measurement within a second — the regular poll
    /// is every ten.
    private func pollUntilFirstLatency() async {
        for _ in 0..<10 {
            guard isConnected, latencyAt == nil, !tunnelSearching else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await pollStatus()
        }
    }

    /// The tunnel's status: the line in use's time (the chip), the Searching state, and the measurements.
    func pollStatus() async {
        guard vpn.isActive else { tunnel = nil; return }
        if let reply = await vpn.send(.status) { take(reply) }
        refreshTunnelResults()
        await watchExit()
    }

    private func take(_ reply: TunnelReply) {
        tunnel = reply
        if let ms = reply.latencyMs, let at = reply.latencyAt { latencyMs = ms; latencyAt = at }   // nil until the extension measured
        let wasSearching = tunnelSearching
        tunnelSearching = reply.searching ?? false
        searching = tunnelSearching && (reply.searchSaid ?? true)   // 4.0.0: what the screen says; a tunnel that does not know the field: at once, as before
        expired = reply.expired ?? false
        if searching { outcomeKey = nil }
        if rateOnLatency, latencyMs > 0, let at = latencyAt, Date().timeIntervalSince(at) < 60 {
            rateOnLatency = false
            askForRating()
        }
        if tunnelSearching, !expired {   // expired: no refetch of a 403 every few minutes (the tunnel's own state: the fetches begin with the search, not with its word on the screen)
            let now = ProcessInfo.processInfo.systemUptime
            if !wasSearching { searchFetch.began(now: now) }   // a search that begins right after the last one ended goes on with its pace (SearchFetch)
            if searchFetch.due(now: now), !refreshing { Task { await refetchWhileSearching() } }
        } else if wasSearching {
            searchFetch.ended(now: ProcessInfo.processInfo.systemUptime)
        }
        // Auto left a dead line (2.1): one quiet fetch, so the box hears of it soon and the lines are fresh — at most one in ten minutes
        if let at = reply.failoverAt, at > (lastFailoverSeen ?? .distantPast) {
            lastFailoverSeen = at
            if (lastFailoverFetchAt.map { Date().timeIntervalSince($0) } ?? .infinity) >= 600, !refreshing {
                lastFailoverFetchAt = Date()
                Task { await refreshQuietly(reason: "failover") }
            }
        }
    }

    /// No line answers: the subscription fetched again (the link's own route works when the tunnel does not); other
    /// lines reach the running tunnel as a reload. Paced by its outcome (3.1.0, SearchFetch): a call no way answered is
    /// tried again after 5, 10, then every 20 seconds; one the box answered without other lines once more after 20 s.
    private func refetchWhileSearching() async {
        guard !refreshing else { return }
        let policy = AutoPolicy.parse(snapshot?.info.autoPolicy)
        searchFetch.started(now: ProcessInfo.processInfo.systemUptime, policy: policy)
        lastFetchAnswered = true
        await refreshQuietly(reason: "searching")
        searchFetch.done(now: ProcessInfo.processInfo.systemUptime, answered: lastFetchAnswered, policy: policy)
    }

    /// A connection the customer made that works (its first measured time landed) counts towards the rating ask
    /// (RatePrompt). When one is due, iOS shows its own card — stars and "Not Now"; Apple allows no other prompt,
    /// shows it at most three times a year and never in a TestFlight build.
    private func askForRating() {
        var prompt = store.ratePrompt
        let due = prompt.connected()
        let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
        if due, scene != nil { prompt.asked() }
        store.ratePrompt = prompt
        if due, let scene = scene {
            AppLog.info("rating: asked (\(prompt.asks) of \(RatePrompt.maxAsks))")
            SKStoreReviewController.requestReview(in: scene)
        }
    }

    // MARK: importing

    func handleIncoming(_ url: URL) async {
        if url.scheme?.lowercased() == "https" {
            await importLink(url.absoluteString, source: .link)
            return
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let host = (components.host ?? "").lowercased()
        guard ["install-sub", "install-config", "import", "add"].contains(host) else { return }
        var link = components.queryItems?.first { $0.name == "url" }?.value ?? ""
        if link.isEmpty, host == "import" || host == "add" {
            let prefix = "\(url.scheme ?? "")://\(host)/"
            link = String(url.absoluteString.dropFirst(prefix.count))
        }
        let name = components.queryItems?.first { $0.name == "name" }?.value ?? components.fragment
        if let n = name, !n.isEmpty, !link.contains("#") { link += "#" + n }
        await importLink(link, source: .link)
    }

    func importFromClipboard(_ link: String) async {
        // by account, not by text: the deleted link may carry a name or an earlier address
        guard link != clipboardTried, !EthaLink.sameAccount(link, store.deletedLink) else { return }
        guard !EthaLink.sameAccount(link, snapshot?.url) else { return }   // its own (4.0.0: an ended phone looks too): a renewal arrives by the refresh
        clipboardTried = link
        await importLink(link, source: .clipboard)
    }

    func importLink(_ raw: String, source: ImportSource) async {
        guard let link = EthaLink.extract(from: raw) else {
            banner = BannerMessage(text: L(source == .paste || source == .clipboard ? "clipboard.nolink" : "link.invalid"), kind: .error)
            return
        }
        if source != .clipboard { store.deletedLink = nil }
        refreshing = true
        defer { refreshing = false }
        do {
            let snap = try await importer.fetchAndStore(link: link)
            await afterFetch(byHand: true)   // a link or a token the customer has just given: what it brings is taken now
            banner = BannerMessage(text: L("link.added"), kind: .ok)
            AppLog.info("import (\(source.rawValue)): \(snap.lines.count) lines")
            if !vpn.isActive, phase == .idle { await connectTapped() }
        } catch {
            AppLog.warn("import (\(source.rawValue)) failed: \(error)")
            banner = BannerMessage(text: importer.message(for: error), kind: .error)
            await noteFetchFailure(error)
        }
    }

    // MARK: refreshing

    @discardableResult
    func refreshQuietly(reason: String) async -> Bool {
        guard hasSubscription, !refreshing else { return false }
        refreshing = true
        defer { refreshing = false }
        do {
            _ = try await importer.refresh()
            await afterFetch()
            AppLog.info("quiet refresh (\(reason)) ok")
            return true
        } catch {
            AppLog.warn("quiet refresh (\(reason)) failed: \(error)")
            if case .network? = error as? SubscriptionImporter.FetchError { lastFetchAnswered = false }   // no way reached the box: the search's next call comes sooner
            await noteFetchFailure(error)
            return false
        }
    }

    /// Refresh: the configs fetched now, with a word at the end.
    func refreshNow() async {
        guard hasSubscription, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            _ = try await importer.refresh()
            await afterFetch(byHand: true)   // the customer pressed Refetch: what it brings is taken now
            banner = BannerMessage(text: L("refreshed"), kind: .ok)
        } catch {
            banner = BannerMessage(text: importer.message(for: error), kind: .error)
            await noteFetchFailure(error)
        }
    }

    /// After any fetch: the screen, and the running tunnel told when the lines changed (it holds the set it started with).
    /// `byHand`: the customer asked for this fetch (Refetch, a link or a token just given) — the tunnel reloads at once
    /// (`.reload`), as it always did: Refetch is what the app and the bot tell a customer whose lines serve badly to press,
    /// and it must do something. A fetch the app made by itself (4.0.0, `.linesCame`): other lines of the same account wait
    /// in the tunnel for a quiet moment (PacketTunnelProvider.linesArrived). Another country (`.reloadCut`) is dropped and
    /// reloaded at once either way, as before.
    private func afterFetch(byHand: Bool = false) async {
        reload()
        if store.linesChanged {
            store.linesChanged = false
            let moved = store.exitMoved      // another country (3.0.2): what the apps hold open is dropped, or it stays on the old one
            store.exitMoved = false
            if vpn.isActive {
                AppLog.info(moved ? "the fetch brought another country: the tunnel drops what is open and reloads"
                                  : byHand ? "the fetch brought other lines: the tunnel reloads"
                                  : "the app's own fetch brought other lines: the tunnel takes them at a quiet moment (another account or user id at once)")
                _ = await vpn.send(moved ? .reloadCut : (byHand ? .reload : .linesCame))
                await pollStatus()
            }
        } else if byHand, vpn.isActive {
            // 4.0.0: this fetch brought nothing new — but lines an earlier fetch of the app's own brought may still wait in the
            // tunnel, and the customer has now asked: they are taken at once (PacketTunnelProvider.takeByHand)
            _ = await vpn.send(.takeNow)
            await pollStatus()
        }
        if vpn.isActive { _ = await vpn.send(.fetched); await pollStatus() }   // the engine reads the fresh advice; an expired subscription is back (2.1.2)
    }

    /// A fetch that ended with the box's word that the subscription ended (a signed 403, 2.1.2): the card re-read (the importer set
    /// its expiry), the running tunnel told — its engine stops looking and the screen says Expired.
    private func noteFetchFailure(_ error: Error) async {
        if case .devices(let limit, let active)? = error as? SubscriptionImporter.FetchError { showServers = false; devicesLimit = DevicesLimit(limit: limit, active: active); return }   // 3.0.0 (the sheet away first: one presentation at a time)
        guard case .expired? = error as? SubscriptionImporter.FetchError else { return }
        reload()
        if vpn.isActive { _ = await vpn.send(.expired); await pollStatus() }
    }

    // MARK: the Servers box (3.0.0)

    /// The customer's choice: kept until the box confirms it on the next fetch (X-Etha-Exit-Set → X-Etha-Exit). The fetch goes now: the box renames
    /// this phone's user and new connections take the country; what is already open stays on the old one, so the answer that confirms another
    /// country makes the tunnel drop what is open (3.0.2: SubscriptionImporter sets exitMoved, afterFetch sends .reloadCut). Not connected, Connect follows.
    func chooseExit(_ code: String) async {
        store.exitWant = code.isEmpty ? "auto" : code
        exitDown = false; exitFails = 0; exitWaitUntil = nil; exitWatchedAt = nil
        reload()
        if !vpn.isActive, phase == .idle { await connectTapped() }   // the tunnel first: the fetch can ride through it, and the choice needs no reconnect
        await sendPendingChoice(code)
    }

    /// The pending choice to the box: a fetch that carries it — after a fetch already running, whose headers were built before the choice.
    /// The answer settles it (the box's word stands); a choice the box did not apply gets a word.
    private func sendPendingChoice(_ code: String) async {
        guard !sendingChoice else { return }
        sendingChoice = true
        defer { sendingChoice = false }
        var waited = 0
        while refreshing, waited < 240 { try? await Task.sleep(nanoseconds: 250_000_000); waited += 1 }
        guard store.exitWant != nil else { return }
        if await refreshQuietly(reason: "exit"), store.exitWant == nil, exitShown != code {
            banner = BannerMessage(text: L("server.notapplied"), kind: .error)
        }
    }

    /// The sheet's figures: every country measured through the line in use — the tunnel's probe of that line, a HEAD to the country's /exit.
    /// The box's own probe rides along as the control: a dead line fails every country, a dead card only its own.
    func measureExits() async {
        guard vpn.isActive, !measuringExits else { return }
        let targets = exits.filter { !$0.probe.isEmpty }
        guard !targets.isEmpty else { return }
        measuringExits = true
        defer { measuringExits = false }
        exitWatchedAt = Date()
        var urls = targets.map { Self.probeURL($0.probe) }
        if !urls.contains(Self.probeURL(Etha.probeBoxIP)) { urls.append(Self.probeURL(Etha.probeBoxIP)) }
        guard let reply = await vpn.send(.measure(urls)), let got = reply.measured else { return }
        var m = exitMeasured
        for e in targets { if let ms = got[Self.probeURL(e.probe)] { m[e.code] = ms } }
        exitMeasured = m; store.exitMeasured = m
        judgeExit(got)
    }

    /// Every 30 s while connected on a country of its own (pollStatus, every 10 s): its probe and the box's; two failures in a row are the red state.
    func watchExit() async {
        guard vpn.isActive, let mine = exits.first(where: { $0.code == exitShown }), mine.routed else { if exitDown { exitDown = false; exitFails = 0 }; return }
        if measuringExits { return }
        if let at = exitWatchedAt, Date().timeIntervalSince(at) < 30 { return }
        exitWatchedAt = Date()
        let url = Self.probeURL(mine.probe)
        guard let reply = await vpn.send(.measure([url, Self.probeURL(Etha.probeBoxIP)])), let got = reply.measured, let ms = got[url] else { return }
        var m = exitMeasured; m[mine.code] = ms; exitMeasured = m; store.exitMeasured = m
        judgeExit(got)
    }

    static func probeURL(_ ip: String) -> String { "http://\(ip)\(Etha.exitProbePath)" }

    /// The verdict on the chosen country from one batch of probes (url → ms): judged only when the line itself answered (the box's probe),
    /// never while every line is dead or the subscription ended — those states have their own words.
    private func judgeExit(_ got: [String: Int64]) {
        guard let mine = exits.first(where: { $0.code == exitShown }), mine.routed, let ms = got[Self.probeURL(mine.probe)] else { return }
        if tunnelSearching || expired { exitFails = 0; return }
        if let control = got[Self.probeURL(Etha.probeBoxIP)], control <= 0 { return }   // the line is dead, not the country: Auto is on it
        if ms <= 0 {
            exitFails += 1
            if exitFails >= 2, exitWaitUntil.map({ Date() > $0 }) ?? true { exitDown = true }
        } else { exitFails = 0; exitDown = false }
    }

    /// "Keep waiting": the red state put away for ten minutes; the country stays chosen.
    func keepWaiting() { exitWaitUntil = Date().addingTimeInterval(600); exitDown = false; exitFails = 0 }

    // MARK: connecting

    /// Connect, from the update gate (3.1.1): never the other half of the button — a tunnel that is up or coming up is left alone.
    func connectPastUpdate() async {
        guard !vpn.isActive, phase == .idle else { return }
        await connectTapped()
    }

    func connectTapped() async {
        guard hasSubscription else { return }
        if vpn.isActive {
            phase = .disconnecting
            vpn.stop()
            guardPhase(.disconnecting, seconds: Etha.connectGuard)
            return
        }
        phase = .connecting
        // The line to start on: the best of results younger than delayFresh; else the line used last; else the first.
        // Nothing is waited for: the extension measures every line through the running core as soon as the tunnel is
        // up and moves new connections to a better one by itself (AutoEngine).
        let selectedOk = selection.selectedLineId.map { id in lines.contains { $0.id == id } } ?? false
        let selected = selectedOk ? selection.selectedLineId : nil
        let lastMeasured = [selection.lastTestAt, store.tunnelState.lastRoundAt].compactMap { $0 }.max()
        let start = AutoSelect.resultsFresh(lastTestAt: lastMeasured) ? (AutoSelect.best(candidates) ?? selected) : selected
        guard let chosen = start ?? lines.first?.id else {
            phase = .idle
            banner = BannerMessage(text: L("no.line"), kind: .error)
            return
        }
        store.updateSelection { $0.selectedLineId = chosen; $0.pinned = false }
        selection = store.selection
        await startTunnel()
    }

    private func startTunnel() async {
        guard let id = selection.selectedLineId else { phase = .idle; return }
        do {
            try await vpn.start(lineId: id)
            guardPhase(.connecting, seconds: Etha.connectGuard)
        } catch {
            phase = .idle
            AppLog.error("start failed: \(error)")
            let denied = (error as NSError).domain == NEVPNErrorDomain && (error as NSError).code == NEVPNError.configurationReadWriteFailed.rawValue
            banner = BannerMessage(text: L(denied ? "vpn.denied" : "vpn.failed"), kind: .error)
        }
    }

    /// The system answers with a status change; if none comes, the button must not stay dead.
    private func guardPhase(_ expected: Phase, seconds: TimeInterval) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self = self, self.phase == expected else { return }
            self.phase = .idle
        }
    }

    // MARK: testing

    /// Test latency: connected, the extension measures every line through the running core and says what it did
    /// (switched, kept, none); disconnected, a temporary Xray in this process measures them (LineTester) and the best is
    /// the line the next Connect starts on. Either way the result is kept for the box (LineReport) and a quiet fetch
    /// carries it there. No line is named.
    func testLatency() async {
        guard hasSubscription, !testing, phase == .idle else { return }
        testing = true
        outcomeKey = nil
        defer { testing = false }
        if vpn.isActive {
            let started = Date()
            if let reply = await vpn.send(.ping) {
                take(reply)
                switch reply.outcome {
                case "switched": outcomeKey = "switched.faster"
                case "kept": outcomeKey = "on.fastest"
                case "void": break                              // 3.1.2: the phone slept under the test — nothing was measured, nothing is said
                default: outcomeKey = "no.line.answers"
                }
            }
            refreshTunnelResults()
            AppLog.info(String(format: "test: %d lines through the tunnel in %.1f s: %@", lines.count, Date().timeIntervalSince(started), outcomeKey ?? "?"))
            await refreshQuietly(reason: "report")   // the report of that test reaches the box now
            return
        }
        store.updateSelection { $0.results = [:] }
        selection = store.selection
        let started = Date()
        let results = await LineTester.testAll(lines, bindInterface: nil)
        store.updateSelection { $0.results = results; $0.lastTestAt = Date() }
        selection = store.selection
        let best = AutoSelect.best(candidates)
        if let best = best { store.updateSelection { $0.selectedLineId = best }; selection = store.selection }
        let bestMs = best.map { results[$0] ?? -1 } ?? -1
        let ordered = lines.sorted { $0.order < $1.order }
        if let report = LineReport.build(now: Date(), trigger: "manual", inUseRemark: ordered.first { $0.id == best }?.remark, switched: false,
                                         results: ordered.map { ($0.remark, results[$0.id] ?? 0) }) {
            store.updateTunnelState { $0.lineReport = report }
        }
        let summary = ordered.map { line -> String in
            let ms = results[line.id] ?? 0
            return "\(line.displayName)=\(ms > 0 ? "\(ms)ms" : (ms < 0 ? "failed" : "untested"))"
        }.joined(separator: ", ")
        AppLog.info(String(format: "test: %d lines in %.1f s, tunnel down: %@", lines.count, Date().timeIntervalSince(started), summary))
        if bestMs > 0 {
            outcomeKey = "ready"
            banner = BannerMessage(text: L("ready.ms", bestMs), kind: .ok)
        } else {
            outcomeKey = "no.line.answers"
            banner = BannerMessage(text: L("no.line"), kind: .error)
        }
        await refreshQuietly(reason: "report")
    }

    // MARK: delete account

    func deleteAccount() async {
        let link = snapshot?.url
        if vpn.isActive { vpn.stop() }
        await vpn.remove()
        RefreshScheduler.cancel()
        store.wipe(rememberingDeletedLink: link)
        clipboardTried = nil
        tunnel = nil
        phase = .idle
        searching = false; tunnelSearching = false; testing = false; latencyMs = 0; latencyAt = nil; outcomeKey = nil
        exitDown = false; exitFails = 0; exitWaitUntil = nil; exitWatchedAt = nil
        reload()
        banner = BannerMessage(text: L("delete.done"), kind: .ok)
        AppLog.info("account deleted from this phone")
    }
}
