import Foundation
import NetworkExtension
import Network
import SkyRayCore
import SkyRayXray
import SkyRayHev

enum TunnelError: Error, CustomStringConvertible {
    case noSubscription
    case noTunFD
    case hevExited(Int32)
    case balancer(String)
    var description: String {
        switch self {
        case .noSubscription: return "no subscription on this phone"
        case .noTunFD: return "the tunnel's file descriptor was not found"
        case .hevExited(let code): return "the packet tunnel stopped (code \(code))"
        case .balancer(let e): return "the balancer could not be held to the line: \(e)"
        }
    }
}

/// The shape of an iOS Xray tunnel that is known to fit the extension's memory: Xray listens on a loopback SOCKS5
/// port, hev-socks5-tunnel turns the utun's IP packets into SOCKS5 connections to it. The app writes the
/// subscription and the chosen line into the App Group; this side only reads them, runs the two and answers the
/// app's questions. Xray holds every line of the subscription behind one balancer, and AutoEngine holds the balancer
/// to the best line by measuring through that Xray — so a change of line never restarts anything (Auto's design,
/// 2026-10-29). Memory is the constraint (about 50 MiB for the whole process).
///
/// 3.1.0: while no line answers and the app is not on screen, this side also fetches the subscription by itself
/// (tunnelFetch: the same code as the app's, Shared/SubscriptionImporter.swift) and reloads on the lines the box sends —
/// until 3.0.2 a cut iPhone waited for its owner to open the app — and it loads the lines a fetch stored while the app
/// was in the background (iOS's refresh). The fetch is made only while the app is not asking for the status (then the app
/// makes it), the phone is awake, a network is there and the footprint is below fetchCeilingMB; its answer is bounded
/// (Etha.tunnelMaxBody); its pace is this object's and outlives the engine (FetchPacing); an answer that asking again
/// will not change, three times running, ends the tunnel's own fetching for the session (the app shows what is wrong).
/// With a line that carries none of this runs, but for one look every fifteen seconds at when the stored subscription
/// last changed.
///
/// 4.0.0: other lines no longer reload the tunnel at once (linesArrived). Whichever fetch brings them by itself — the app's
/// own (its "lines"), the tunnel's own, one nobody told the tunnel of — they are handed to the engine, which asks for the
/// reload at a quiet moment (AutoEngine.linesWait, onTakeLines → takeWaitingLines; AutoCalm has the rule and why). Another
/// country, another account, another user id and the customer's own act (Refetch, a link just given: "reload") reload at
/// once, as before.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let store = SkyRayStore.appGroup()
    private lazy var log = RingLog(url: store.tunnelLogURL)
    private let queue = DispatchQueue(label: "com.allion.skyray.tunnel")
    private let hev = HevTunnel()
    private let hevLock = NSLock()                // the four below: read on hev's own thread when it ends, written on `queue`
    private var hevRunning = false
    private var hevStopOrdered = false            // our own stop for a change of country (3.0.2): its end is no failure
    private var hevEnded = false                  // …and it has ended: whoever sees this first starts it again
    private var hevWaiter: DispatchSemaphore?     // reloadLines waiting for that end
    private var tunFD: Int32 = -1
    private var socksPort = Etha.socksPortFallback
    private var apiPort = Etha.apiPortFallback
    private var probePorts: [String: Int] = [:]
    private var lines: [Line] = []
    private var active: Line?
    private var engine: AutoEngine?
    private var memoryTimer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var pathWasSatisfied = true
    private var stopping = false
    private var memoryTicks = 0
    private var lastGuardAt = Date.distantPast
    /// iOS kills the extension at about 50 MiB; Xray restarted in place (hev stays) costs a second.
    private let guardMB = 46.5
    /// The tunnel fetches by itself only below this footprint (3.1.0): the fetch — two or three TLS connections in the Go
    /// core, the lines rebuilt — and the reload that may follow need room under the system's limit.
    private let fetchCeilingMB = 38.0
    /// A reload at or above this footprint waits for the core's collector (once a second) between stopping the old Xray and
    /// starting the new: for that second both would otherwise be in memory.
    private let reloadPauseMB = 34.0
    private var fetching = false
    private var fetchTask: Task<Void, Never>?        // the fetch that is out: cancelled when the tunnel stops (nothing is stored after that)
    private var fetchSampler: DispatchSourceTimer?   // the footprint read four times a second while a fetch is out: the peak the 5-s log cannot see
    private let pacing = FetchPacing()               // the pace of the engine's calls: it outlives each engine (a reload makes a new one)
    private var asleep = false                       // between sleep() and wake(): nothing new is started
    private var refusals = 0                         // answers in a row that asking again will not change (a link the box does not know, the device limit)
    private var fetchOff: String?                    // why the tunnel no longer fetches by itself in this session (left to the app)
    private var noFetchSaid: [String: Date] = [:]    // when each reason for making no fetch was last written to the log
    private var snapshotLookedAt: Date?              // the stored subscription's modification time when it was last compared with the running lines
    private var storedDiffersSince: Date?            // …and since when it was found to hold other lines than Xray does
    private var lastStatusAt = Date.distantPast      // the app last asked for the status then: while it asks, it is on screen and fetches by itself
    private var tunnelFetches = 0
    private var fetchSkips = 0
    private var peakMB = 0.0
    private var runningFingerprint: String?          // LineReport.fingerprint of the lines Xray holds: the stored set is compared with it
    private var runningToken: String?                // 4.0.0: …and whose they are (the link's token): another account's lines do not wait
    private var linesFetchedAsleep = false           // 4.0.0: the tunnel's own fetch brought other lines while the phone slept: they are handed over at the wake, at once

    // MARK: lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            self.stopping = false
            guard let snapshot = self.store.loadSnapshot(), !snapshot.lines.isEmpty else {
                self.log.error("start: no subscription"); completionHandler(TunnelError.noSubscription); return
            }
            self.lines = snapshot.lines.sorted { $0.order < $1.order }
            self.runningFingerprint = LineReport.fingerprint(self.lines)
            self.runningToken = EthaLink.token(of: snapshot.url)
            AppLog.shared = self.log                 // the shared fetch (3.1.0) writes its lines into the tunnel's log here
            self.fetching = false; self.tunnelFetches = 0; self.fetchSkips = 0; self.peakMB = 0
            self.pacing.search = SearchFetch(); self.pacing.lastSearchFetchAt = -1_000_000; self.pacing.lastFailoverFetchAt = -1_000_000; self.pacing.pullTimes = []
            self.pacing.saidLeftAt = -1_000_000
            self.linesFetchedAsleep = false
            self.asleep = false; self.refusals = 0; self.fetchOff = nil; self.noFetchSaid = [:]
            self.snapshotLookedAt = self.snapshotModified(); self.storedDiffersSince = nil
            // a report the tunnel's own fetch carried is cleared here, on this queue: the engine writes the same file from it
            SubscriptionImporter.reportSpent = { [weak self] sent in
                self?.queue.async { self?.store.updateTunnelState { if $0.lineReport == sent { $0.lineReport = nil } } }
            }
            let wanted = (options?["lineId"] as? String) ?? self.store.selection.selectedLineId
            let line = self.lines.first { $0.id == wanted } ?? self.lines[0]
            self.log.info(String(format: "start: %ld lines, memory %.1f MiB", self.lines.count, MemoryFootprint.currentMB()))
            self.setTunnelNetworkSettings(TunnelSettings.make()) { error in
                if let error = error {
                    self.log.error("settings: \(error)"); completionHandler(error); return
                }
                self.queue.async {
                    do {
                        guard let fd = TunFD.find(in: self) else { throw TunnelError.noTunFD }
                        self.tunFD = fd
                        self.assignPorts()
                        try self.startXray(on: line)
                        self.startHev()
                        let version = LibXrayBridge.xrayVersion()
                        self.store.updateTunnelState { $0.startedAt = Date(); $0.xrayVersion = version; $0.results = nil; $0.lastRoundAt = nil
                                                       $0.searching = nil; $0.searchSaid = nil; $0.outage = nil; $0.failoverAt = nil; $0.latencyMs = nil; $0.latencyAt = nil; $0.expired = nil
                                                       $0.searchMark = nil; $0.peakMB = nil; $0.tunnelFetches = nil; $0.fetchSkips = nil }
                        self.log.info("tunnel up: xray \(version), fd \(fd), socks \(self.socksPort), api \(self.apiPort)")
                        self.startEngine(on: line, policy: AutoPolicy.parse(snapshot.info.autoPolicy), hint: Hint.parse(snapshot.info.hint))
                        self.startMemoryLog()
                        self.startPathMonitor()
                        completionHandler(nil)
                    } catch {
                        self.log.error("start: \(error)")
                        try? LibXrayBridge.stopXray()
                        completionHandler(error)
                    }
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            self.stopping = true
            self.fetchTask?.cancel(); self.fetchTask = nil     // a fetch still out stores nothing after this (fetchAndStore checks)
            self.stopFetchSampler()
            self.engine?.stop(); self.engine = nil
            self.memoryTimer?.cancel(); self.memoryTimer = nil
            self.pathMonitor?.cancel(); self.pathMonitor = nil
            self.hevLock.lock(); let hevUp = self.hevRunning; self.hevLock.unlock()
            if hevUp { self.hev.stop() }      // hev's quit waits for ever when hev has already ended (its event fds are closed)
            try? LibXrayBridge.stopXray()
            self.active = nil
            self.store.updateTunnelState { $0.activeLineId = nil; $0.startedAt = nil; $0.searching = nil; $0.searchSaid = nil; $0.outage = nil; $0.latencyMs = nil }
            self.log.info("tunnel down: reason \(reason.rawValue)")
            completionHandler()
        }
    }

    /// The phone sleeps: the engine's clock stops, and nothing new is started until it wakes — no fetch, no reload (an engine
    /// made while asleep is paused at once), no look at the stored lines. A fetch already out runs to its end; lines it brings
    /// are loaded at the wake.
    override func sleep(completionHandler: @escaping () -> Void) {
        queue.async { self.asleep = true; self.engine?.pause(); completionHandler() }
    }

    override func wake() {
        queue.async {
            self.asleep = false
            self.engine?.resume()
            // 4.0.0: lines the tunnel's own fetch brought while the phone slept are handed over now, as 3.1.2 loaded them at the
            // wake — that fetch was whole when it ended and needs no second look at the store (the independent review's finding:
            // they waited fifteen seconds of awake time). They are the answer to a search's call: an engine that still searches
            // has them taken at its next look, or at once when the search is half a minute old by the wall clock.
            if self.linesFetchedAsleep, !self.stopping {
                self.linesFetchedAsleep = false
                let cut = self.store.exitMoved
                self.store.linesChanged = false; self.store.exitMoved = false
                if !self.linesArrived(cut: cut, from: "the fetch that ended while the phone slept") { self.engine?.onFetched(own: true) }
                return
            }
            self.loadStoredLinesIfNew()
        }
    }

    // MARK: the cores

    /// The loopback ports: SOCKS for hev, the API for the balancer, one probe inbound per line.
    private func assignPorts() {
        let wanted = 2 + lines.count
        if let ports = try? LibXrayBridge.getFreePorts(wanted), ports.count == wanted {
            socksPort = ports[0]; apiPort = ports[1]
            probePorts = Dictionary(uniqueKeysWithValues: zip(lines.map { $0.id }, ports.dropFirst(2)))
        } else {
            socksPort = Etha.socksPortFallback; apiPort = Etha.apiPortFallback
            probePorts = Dictionary(uniqueKeysWithValues: lines.enumerated().map { ($1.id, Etha.probePortFallback + $0) })
        }
    }

    /// Xray with every line behind the balancer, the balancer held to `line` before hev feeds it a single connection.
    private func startXray(on line: Line) throws {
        let assets = Bundle.main.resourceURL?.path ?? Bundle.main.bundlePath
        setenv("XRAY_LOCATION_ASSET", assets, 1)
        let entries = lines.map { (id: $0.id, outboundJSON: $0.outboundJSON, probePort: probePorts[$0.id] ?? Etha.probePortFallback) }
        let config = try XrayConfigBuilder.autoConfig(lines: entries, socksPort: socksPort, apiPort: apiPort,
                                                      assetDir: assets, xrayLogPath: store.xrayLogURL.path)
        try LibXrayBridge.runXray(configJSON: config)
        try holdBalancer(to: line)
        active = line
        store.updateTunnelState { $0.activeLineId = line.id; $0.switchedTo = nil; $0.switchedAt = nil }
        log.info("xray up, \(lines.count) lines, on \(line.remark)")
    }

    /// The API inbound answers as soon as Xray runs; a dial that lands before it listens is tried again.
    private func holdBalancer(to line: Line) throws {
        var lastError: Error?
        for attempt in 0..<5 {
            do {
                try LibXrayBridge.balancerOverride(api: "127.0.0.1:\(apiPort)", balancer: Etha.autoBalancerTag, target: XrayConfigBuilder.lineTag(line.id))
                return
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.1 * Double(attempt + 1))
            }
        }
        throw TunnelError.balancer("\(lastError.map { "\($0)" } ?? "?")")
    }

    /// hev-socks5-tunnel on the utun fd; its exit for any reason other than our stop takes the tunnel down. A stop of ours for a
    /// change of country (stopHevForCut) is followed by a new start on the same fd: hev does not close a fd it was given.
    private func startHev() {
        let config = HevTunnel.config(mtu: Etha.tunnelMTU, ipv4: Etha.tunnelIPv4, ipv6: Etha.tunnelIPv6, socksPort: socksPort)
        hevLock.lock(); hevRunning = true; hevEnded = false; hevLock.unlock()
        hev.start(config: config, tunFD: tunFD) { [weak self] code in
            guard let self = self else { return }
            self.hevLock.lock()
            self.hevRunning = false
            let ours = self.hevStopOrdered, waiter = self.hevWaiter
            if ours { self.hevStopOrdered = false; self.hevEnded = true }
            self.hevLock.unlock()
            if ours {
                if let waiter = waiter { waiter.signal(); return }      // reloadLines starts it again
                self.queue.async {                                       // it ended after reloadLines had stopped waiting: started again here
                    self.hevLock.lock(); let pending = self.hevEnded; self.hevEnded = false; self.hevLock.unlock()
                    guard pending, !self.stopping else { return }
                    self.log.warn("hev ended late after a stop of ours: started again")
                    self.startHev()
                }
                return
            }
            self.queue.async {
                guard !self.stopping else { return }
                self.log.error("hev-socks5-tunnel exited (\(code))")
                self.cancelTunnelWithError(TunnelError.hevExited(code))
            }
        }
    }

    /// hev stopped for a change of country, and its end awaited: it terminates every session it carries, so every connection an
    /// app holds through the tunnel is dropped and its SOCKS connection to Xray with it. → true when it has ended and the caller
    /// starts it again; false when it was not running, or has not ended in five seconds (then its own end starts it again).
    private func stopHevForCut() -> Bool {
        let waiter = DispatchSemaphore(value: 0)
        hevLock.lock()
        guard hevRunning else { hevLock.unlock(); return false }
        hevStopOrdered = true; hevEnded = false; hevWaiter = waiter
        hevLock.unlock()
        hev.stop()
        _ = waiter.wait(timeout: .now() + 5)
        hevLock.lock()
        let ended = hevEnded
        hevWaiter = nil
        if ended { hevEnded = false }
        hevLock.unlock()
        return ended
    }

    private func startEngine(on line: Line, policy: AutoPolicy, hint: Hint?) {
        let members = lines.map { AutoEngine.Line(id: $0.id, remark: $0.remark, order: $0.order, probePort: probePorts[$0.id] ?? Etha.probePortFallback,
                                                  server: Backups.server(ofLink: $0.link)) }
        let engine = AutoEngine(queue: queue, store: store, log: log, lines: members, policy: policy, apiPort: apiPort, current: line.id,
                                network: networkSignature, hint: hint, pacing: pacing,
                                traffic: { [weak self] in
                                    let s = self?.hev.stats()
                                    return (up: Int64(s?.txBytes ?? 0), down: Int64(s?.rxBytes ?? 0))
                                },
                                payload: { [weak self] in                     // 3.1.1: the stall detector's — the sessions' TCP payload
                                    let p = self?.hev.payload()
                                    return (up: Int64(p?.tcpUp ?? 0), down: Int64(p?.tcpDown ?? 0), answered: Int64(p?.tcpAnswered ?? 0))
                                },
                                onSwitch: { [weak self] member, reason in self?.lineChanged(to: member, reason: reason) })
        engine.onWantFetch = { [weak self] reason in self?.tunnelFetch(reason: reason) }   // 3.1.0: no line answers, or a dead line was left
        engine.networkDown = !pathWasSatisfied                                            // 3.1.1: an engine made while the phone has no network knows it
        engine.onMeasured = { [weak self] in self?.notePeak() }                           // after many lines at once: the footprint, for the peak
        engine.onTakeLines = { [weak self] in self?.queue.async { self?.takeWaitingLines() } }   // 4.0.0: the moment for the lines that wait — after the engine's own step has ended
        self.engine = engine
        engine.start()
        if asleep { engine.pause() }                                                      // made while the phone sleeps (a fetch that was out brought lines): its clock starts at the wake
    }

    // MARK: the tunnel's own fetch (3.1.0)

    /// The app asked for the status within the last seconds: it is on screen, sees the same state and fetches by itself.
    private var appIsWatching: Bool { Date().timeIntervalSince(lastStatusAt) < 15 }

    /// How a fetch of the tunnel's own ended.
    private enum FetchOutcome {
        case answered                          // the box's own word and its lines, stored
        case unanswered(String)                // no way reached the box, or what answered was not its word
        case expired                           // the box's own word: the subscription ended
        case refused(String, boxWord: Bool)    // an answer that asking again will not change (a link the box does not know; the device limit, in the box's own word)
        case broken(String)                    // the tunnel cannot use what it fetched: left to the app for this session
        case cancelled                         // the tunnel was stopped meanwhile
    }

    /// The engine wants the subscription fetched again. Made here, by the tunnel's own process, unless the app is on screen,
    /// the phone sleeps or has no network, a fetch is already out, the tunnel has given its own fetching up for this session,
    /// the phone's code is not in the App Group yet, or the footprint is too near the limit — in each of those the engine is
    /// told that no fetch was made and asks again in its own time (SearchFetch.skipped). What repeats is not logged each time.
    private func tunnelFetch(reason: String) {
        guard !stopping, let engine = engine else { return }
        let noFetch: String? = appIsWatching ? "the app is on screen and fetches by itself"
            : fetching ? "a fetch is already out"
            : asleep ? "the phone sleeps"
            : fetchOff != nil ? "left to the app for this session"
            : !pathWasSatisfied ? "no network"
            : nil
        if let why = noFetch {
            sayNoFetch(reason, why)
            engine.fetchDone(reason: reason, answered: nil)
            return
        }
        // the phone's code: written by the app when it is next opened after the update — asked again each time, not given up for the session
        guard let code = store.deviceCode, !code.isEmpty else {
            sayNoFetch(reason, "this phone's code is not in the App Group yet (the app has not been opened since the update)")
            engine.fetchDone(reason: reason, answered: nil)
            return
        }
        // the fetch names this build's version to the box, which refuses an old one with its own word — and that word marks the
        // subscription as ended: never fetch as a version the bundle does not state
        guard SubscriptionImporter.userAgent != Etha.userAgent(version: "0") else {
            leaveFetchingToTheApp("the extension's bundle states no version")
            engine.fetchDone(reason: reason, answered: nil)
            return
        }
        let mb = MemoryFootprint.currentMB()
        notePeak(mb)
        guard mb < fetchCeilingMB else {
            fetchSkips += 1
            let skipped = fetchSkips
            if skipped == 1 || skipped % 30 == 0 {            // said once, then every thirtieth time: this repeats every twenty seconds
                store.updateTunnelState { $0.fetchSkips = skipped }
                log.warn(String(format: "fetch (%@): not made, memory %.1f MiB is too near the limit (%ld such)", reason, mb, skipped))
            }
            engine.fetchDone(reason: reason, answered: nil)
            return
        }
        fetching = true
        tunnelFetches += 1
        let made = tunnelFetches
        store.updateTunnelState { $0.tunnelFetches = made; $0.fetchSkips = self.fetchSkips }
        log.info(String(format: "fetch (%@): the tunnel fetches the subscription by itself, memory %.1f MiB", reason, mb))
        startFetchSampler()
        let importer = SubscriptionImporter(store: store, deviceCode: code, insideTunnel: true)
        fetchTask = Task.detached(priority: .utility) { [weak self] in
            var outcome = FetchOutcome.answered
            do {
                _ = try await importer.refresh()
            } catch SubscriptionImporter.FetchError.network {
                outcome = .unanswered("no way reached the box")
            } catch SubscriptionImporter.FetchError.expired {
                outcome = .expired
            } catch SubscriptionImporter.FetchError.unknownLink {
                outcome = .refused("the link is not known (404)", boxWord: false)
            } catch SubscriptionImporter.FetchError.devices(let limit, let active) {
                outcome = .refused("the device limit: \(active) of \(limit)", boxWord: true)
            } catch SubscriptionImporter.FetchError.noLines {
                outcome = .broken("the lines the box sent could not be built inside the tunnel")
            } catch SubscriptionImporter.FetchError.http(let status) {
                outcome = .unanswered("status \(status), not the box's word")
            } catch SubscriptionImporter.FetchError.emptyBody {
                outcome = .unanswered("an answer without lines")
            } catch is CancellationError {
                outcome = .cancelled
            } catch {
                outcome = .unanswered("\(error)")
            }
            let ended = outcome
            guard let self = self else { return }
            self.queue.async { self.tunnelFetched(reason: reason, outcome: ended) }
        }
    }

    /// Why a fetch the engine asked for is not made — said at most once a reason in five minutes (the engine asks every twenty
    /// seconds): on a test phone "it never fetched" must have its reason in the log.
    private func sayNoFetch(_ reason: String, _ why: String) {
        let now = Date()
        if let last = noFetchSaid[why], now.timeIntervalSince(last) < 300 { return }
        noFetchSaid[why] = now
        log.info("fetch (\(reason)): not made — \(why)")
    }

    /// The tunnel gives its own fetching up for this session — said once; the app, when it is opened, fetches and shows what
    /// is wrong, and its "fetched" or "reload" gives the tunnel its fetching back.
    private func leaveFetchingToTheApp(_ why: String) {
        guard fetchOff == nil else { return }
        fetchOff = why
        log.warn("fetch: the tunnel no longer fetches by itself in this session — \(why): left to the app")
    }

    /// The tunnel's fetch ended: the engine paces its next call by whether the box answered. Other lines (4.0.0): they wait in
    /// the engine (linesArrived) — and since the link has just answered, an engine that is searching looks at the lines it holds
    /// once more and has the new ones taken at once when none answers (AutoEngine.confirm); until 3.1.2 Xray reloaded on them
    /// here. The same lines → the engine reads the fresh advice and, while it is still searching, measures every line once more.
    private func tunnelFetched(reason: String, outcome: FetchOutcome) {
        fetching = false
        fetchTask = nil
        stopFetchSampler()
        notePeak()
        guard !stopping else { return }
        let answered: Bool
        let said: String
        switch outcome {
        case .answered: answered = true; said = "answered"
        case .unanswered(let why): answered = false; said = why
        case .expired: answered = true; said = "the box says the subscription ended"
        case .refused(let why, let boxWord): answered = boxWord; said = why
        case .broken(let why): answered = true; said = why
        case .cancelled: return
        }
        log.info(String(format: "fetch (%@): %@, memory %.1f MiB (peak %.1f)", reason, said, MemoryFootprint.currentMB(), peakMB))
        engine?.fetchDone(reason: reason, answered: answered)
        switch outcome {
        case .answered:
            refusals = 0
            if store.linesChanged {
                guard !asleep else { linesFetchedAsleep = true; log.info("fetch (\(reason)): the box sent other lines; the phone sleeps: loaded when it wakes"); return }
                let cut = store.exitMoved
                store.linesChanged = false; store.exitMoved = false   // done here: the app has nothing left to tell the tunnel when it opens
                // 4.0.0: they wait for a quiet moment (or reload now: another country, account or user id); the engine that lives on
                // reads the fresh advice, and its own call is answered — in a search, the look at the lines it holds follows
                if !linesArrived(cut: cut, from: "fetch (\(reason))") { engine?.onFetched(own: true) }
            } else {
                engine?.onFetched(own: true)                    // the answer to the engine's own call (3.1.2: it counts from when that call was made)
            }
        case .expired:
            refusals = 0
            engine?.onExpired()
        case .refused(let why, _):
            refusals += 1
            if refusals >= 3 { leaveFetchingToTheApp("\(why), three times running") }
        case .broken(let why):
            leaveFetchingToTheApp(why)
        case .unanswered, .cancelled:
            break
        }
    }

    /// When the stored subscription's file last changed.
    private func snapshotModified() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: store.snapshotURL.path))?[.modificationDate] as? Date
    }

    /// The stored lines are not the ones Xray holds: a fetch stored them while nobody told the tunnel — iOS's background
    /// refresh, which runs the app without its screen (until 3.0.2 they waited for the app to be opened), a fetch that ended
    /// while the phone slept, or an app whose word to the tunnel was lost. Looked at every fifteen seconds beside the memory
    /// log, and at the wake: one look at when the file last changed; only when it has changed is it read and its lines
    /// compared with the running ones (by this side's own reckoning, not by a flag the two processes share). The app on
    /// screen sends the reload itself and is given twenty seconds to do so.
    private func loadStoredLinesIfNew() {
        guard !stopping, !fetching, !asleep, let running = runningFingerprint else { return }
        let modified = snapshotModified()
        if modified != snapshotLookedAt {
            snapshotLookedAt = modified
            let stored = store.loadSnapshot().map { LineReport.fingerprint($0.lines.sorted { $0.order < $1.order }) }
            // other lines — or the same lines and another country (the box moved this phone: what is open must be dropped, 3.0.2),
            // which a fetch nobody told the tunnel of leaves as the flag alone
            if let stored = stored, stored != running || store.exitMoved {
                if storedDiffersSince == nil {
                    storedDiffersSince = Date()
                    // 4.0.0: the second saying is asked for in three seconds, not left to the next look fifteen seconds of awake
                    // time on — lines stored while the phone slept (iOS's background refresh) are not held up by the check
                    queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.loadStoredLinesIfNew() }
                }
            } else {
                storedDiffersSince = nil
            }
        }
        guard let since = storedDiffersSince else { return }
        // 4.0.0: believed at its second saying. The look that finds the difference only notes it: a fetch caught between storing its
        // lines and its flags (another country comes as the flag alone) is whole at the next look — fifteen seconds on, or the wake's
        if Date().timeIntervalSince(since) < 2 { return }
        if appIsWatching, Date().timeIntervalSince(since) < 20 { return }
        storedDiffersSince = nil
        let cut = store.exitMoved
        store.linesChanged = false; store.exitMoved = false
        linesArrived(cut: cut, from: "the stored lines are not the ones the tunnel holds (a fetch nobody told it of)")
    }

    /// 4.0.0 — other lines have come with a fetch nobody asked for by hand: the app's own (its "lines"; the customer's own act —
    /// Refetch, a link just given — is "reload" and reloads at once), the tunnel's own, or one nobody told the tunnel of. Until
    /// 3.1.2 the tunnel reloaded on them at once: new connections failed for the second or two Xray took, the engine began anew,
    /// the screen said "Connecting…" — in the middle of whatever the customer was doing, and after every line the phone had
    /// reported as failed. Now only what cannot wait reloads here: another country (`cut` — what is open must not stay where it
    /// was opened), another account or another user id (the box may refuse the old id from that moment), or no engine to judge
    /// the moment. Other lines of the same account are handed to the engine (AutoEngine.linesWait), which asks for the reload
    /// at a quiet moment (onTakeLines → takeWaitingLines): half a minute without a byte while SkyRay is not on screen — this
    /// reload restarts Xray in place, so what is open runs on and nothing shows in the app the customer is in —, five minutes
    /// with SkyRay on screen, never in a wake's first half minute; in a search, when no line of the set held is proved to
    /// carry. → true when the tunnel has reloaded here.
    @discardableResult
    private func linesArrived(cut: Bool, from: String) -> Bool {
        guard !cut, let engine = engine, let running = runningFingerprint,
              let snapshot = store.loadSnapshot(), !snapshot.lines.isEmpty else {
            log.info("\(from): \(cut ? "another country: " : "")reloading on the lines stored")
            reloadLines(cut: cut)
            return true
        }
        let stored = LineReport.fingerprint(snapshot.lines.sorted { $0.order < $1.order })
        // what the file holds has been looked at now, whoever brought it: the look every fifteen seconds has nothing left to find
        snapshotLookedAt = snapshotModified(); storedDiffersSince = nil
        if stored == running {                                   // the set went and came back between two fetches
            log.info("\(from): the lines stored are the ones the tunnel holds: nothing to take")
            engine.linesSettled()
            return false
        }
        if EthaLink.token(of: snapshot.url) != runningToken || LineReport.userIds(stored) != LineReport.userIds(running) {
            log.info("\(from): another account or another user id: reloading on its lines now")
            reloadLines()
            return true
        }
        log.info("\(from): the box sent other lines of the same account: they wait for a quiet moment")
        engine.linesWait()
        return false
    }

    /// 4.0.0: the customer pressed Refetch (or gave a link) and that fetch brought nothing new — but lines an earlier fetch of the
    /// app's own brought may still wait in the engine, and Refetch is what the app and the bot tell a customer whose lines serve
    /// badly to press: the tunnel reloads on them now, as it would have at once until 3.1.2. When the tunnel holds what is stored,
    /// nothing is done. (The second review's finding, on Android: the word "changed" is set only by the fetch that makes the change.)
    private func takeByHand() {
        guard !stopping, let running = runningFingerprint, let snapshot = store.loadSnapshot(), !snapshot.lines.isEmpty else { return }
        if LineReport.fingerprint(snapshot.lines.sorted { $0.order < $1.order }) == running, !store.exitMoved {
            engine?.linesSettled()
            return
        }
        let cut = store.exitMoved
        store.linesChanged = false; store.exitMoved = false
        log.info("the customer asked for a refetch: the lines that waited are taken now")
        reloadLines(cut: cut)
    }

    /// 4.0.0: the engine says the moment has come for the lines that wait — nothing has moved through the tunnel for a while,
    /// or it is searching and they are the way out. Not while a fetch of the tunnel's own is out (what it brings is looked at
    /// when it ends) and not asleep: the engine asks again. A country that moved meanwhile is dropped with the reload, as ever.
    private func takeWaitingLines() {
        guard !stopping, !asleep, !fetching, let engine = engine else { return }
        guard let running = runningFingerprint, let snapshot = store.loadSnapshot(), !snapshot.lines.isEmpty else { engine.linesSettled(); return }
        if LineReport.fingerprint(snapshot.lines.sorted { $0.order < $1.order }) == running, !store.exitMoved {
            log.info("the lines that waited are the ones the tunnel holds again: nothing to take")
            engine.linesSettled()
            return
        }
        let cut = store.exitMoved
        store.linesChanged = false; store.exitMoved = false
        reloadLines(cut: cut)
    }

    /// The engine moved new connections to another line: the App Group learns it and it becomes the selection (the
    /// line the next Connect starts on). The customer is not told which line (2.0.0): only the latency changes.
    private func lineChanged(to member: AutoEngine.Line, reason: String) {
        guard let line = lines.first(where: { $0.id == member.id }) else { return }
        active = line
        store.updateSelection { $0.selectedLineId = line.id }
        store.updateTunnelState { state in
            state.activeLineId = line.id
            state.switchedTo = line.displayName; state.switchedAt = Date()
        }
    }

    /// The app fetched the subscription again and the lines changed: Xray restarts in place on the new set, the engine with
    /// it — the line in use kept when it is still there, else the first. The SOCKS and API ports stay (hev is bound to the
    /// first); a new line gets a probe port of its own. hev stays, and so does what the apps hold open: Xray's stop closes
    /// its listeners and lets the connections it carries run on, each through the outbound connection it already has.
    /// `cut` (3.0.2, another country): hev is stopped first and started again after — it terminates every session, so
    /// nothing open survives, and what the apps dial again leaves from the country the box has just moved this phone to.
    private func reloadLines(cut: Bool = false) {
        guard let snapshot = store.loadSnapshot(), !snapshot.lines.isEmpty else { log.warn("reload: no subscription"); return }
        let fresh = snapshot.lines.sorted { $0.order < $1.order }
        let linesBefore = lines, activeBefore = active, portsBefore = probePorts, tokenBefore = runningToken
        var keep = fresh.first { $0.id == engine?.current } ?? fresh.first { $0.id == active?.id } ?? fresh[0]
        engine?.stop(); engine = nil
        lines = fresh
        runningFingerprint = LineReport.fingerprint(fresh)
        runningToken = EthaLink.token(of: snapshot.url)
        linesFetchedAsleep = false                                         // whatever a fetch brought while the phone slept is in this reload
        snapshotLookedAt = snapshotModified(); storedDiffersSince = nil   // this is the set the file holds: nothing left to compare
        // a line that is gone gives its probe port back (3.1.0): a port handed out again must not meet its old owner when that
        // line returns — two inbounds on one port, and Xray would not start
        let ids = Set(lines.map { $0.id })
        probePorts = probePorts.filter { ids.contains($0.key) }
        let missing = lines.filter { probePorts[$0.id] == nil }
        if !missing.isEmpty {
            let ports = (try? LibXrayBridge.getFreePorts(missing.count)) ?? missing.indices.map { Etha.probePortFallback + 64 + $0 }
            for (line, port) in zip(missing, ports) { probePorts[line.id] = port }
        }
        reasserting = true
        let hevDown = cut ? stopHevForCut() : false
        try? LibXrayBridge.stopXray()
        if MemoryFootprint.currentMB() >= reloadPauseMB {
            Thread.sleep(forTimeInterval: 1.2)                   // the stopped Xray is garbage until the core's collector has run (once a second)
        }
        do {
            try startXray(on: keep)
        } catch {
            // a set that will not start must not turn the VPN off (3.1.0: a reload can come with nobody at the phone): back on
            // the lines the tunnel held, which ran a moment ago
            log.error("reload on \(keep.remark) failed: \(error); back on the \(linesBefore.count) lines of before")
            guard let old = activeBefore ?? linesBefore.first else { reasserting = false; cancelTunnelWithError(error); return }
            lines = linesBefore
            probePorts = portsBefore
            runningFingerprint = LineReport.fingerprint(linesBefore)
            runningToken = tokenBefore
            try? LibXrayBridge.stopXray()
            do {
                try startXray(on: old)
            } catch let second {
                reasserting = false
                log.error("…and the lines of before did not start either: \(second)")
                cancelTunnelWithError(second)
                return
            }
            keep = old
        }
        if hevDown { startHev() }
        reasserting = false
        store.updateTunnelState { $0.results = nil; $0.lastRoundAt = nil; $0.searching = nil; $0.searchSaid = nil; $0.expired = nil }
        startEngine(on: keep, policy: AutoPolicy.parse(snapshot.info.autoPolicy), hint: Hint.parse(snapshot.info.hint))
        notePeak()
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.notePeak() }   // the new Xray's first second, the old one's last
        log.info("reload: xray restarted on \(lines.count) lines, on \(keep.remark)" + (cut ? (hevDown ? "; hev restarted: what was open is dropped" : "; hev was not restarted here (not running, or slow to end)") : ""))
    }

    /// The memory guard: Xray restarted in place on the line in use, the balancer held again (hev stays; what is open runs on
    /// through the stopped instance's own connections until it closes — see reloadLines).
    private func restartXrayInPlace() {
        guard let line = lines.first(where: { $0.id == engine?.current }) ?? active else { return }
        reasserting = true
        try? LibXrayBridge.stopXray()
        do {
            try startXray(on: line)
        } catch {
            reasserting = false
            log.error("restart on \(line.remark) failed: \(error)")
            cancelTunnelWithError(error)
            return
        }
        reasserting = false
        log.info("xray restarted in place on \(line.remark)")
    }

    /// "cell", "wifi" or "other": the network the phone is on, as Auto keeps its memory of the lines (and as the app
    /// remembers its fetch way; SubscriptionImporter.networkSignature reads the interfaces, this the path).
    private var networkSignature = "other"

    private static func signature(of path: Network.NWPath) -> String {   // qualified: NetworkExtension has an NWPath of its own
        if path.usesInterfaceType(.cellular) { return "cell" }
        if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) { return "wifi" }
        return "other"
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        networkSignature = PacketTunnelProvider.signature(of: monitor.currentPath)
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let satisfied = path.status == .satisfied
            let signature = PacketTunnelProvider.signature(of: path)
            self.engine?.networkDown = !satisfied   // 3.1.1: said in every report made meanwhile
            if satisfied, signature == "other", self.networkSignature != "other" {   // the path over our own tunnel (2.1.1): no change of network
                self.pathWasSatisfied = satisfied
                return
            }
            if satisfied && (!self.pathWasSatisfied || signature != self.networkSignature) {
                self.log.info("network: \(self.networkSignature) → \(signature)\(self.pathWasSatisfied ? "" : " (back)"); measuring again in 15 s")
                self.networkSignature = signature
                self.engine?.onNetworkChanged(signature: signature)
            }
            self.pathWasSatisfied = satisfied
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    // MARK: memory

    /// The highest footprint seen: read at the moments that cost memory (a fetch — four times a second while it is out —, a
    /// reload, a measurement of many lines at once) as well as every five seconds; the 5-s log alone cannot see those peaks.
    /// It rides the next fetch (X-Etha-Mem).
    private func notePeak(_ mb: Double? = nil) {
        let now = mb ?? MemoryFootprint.currentMB()
        if now > peakMB { peakMB = now }
    }

    private func startFetchSampler() {
        stopFetchSampler()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.notePeak() }
        t.resume()
        fetchSampler = t
    }

    private func stopFetchSampler() {
        fetchSampler?.cancel(); fetchSampler = nil
    }

    private func startMemoryLog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let mb = MemoryFootprint.currentMB()
            self.notePeak(mb)
            let peak = self.peakMB
            self.store.updateTunnelState { $0.footprintMB = mb; $0.peakMB = peak }
            self.memoryTicks += 1
            if self.memoryTicks % 3 == 0 { self.loadStoredLinesIfNew() }
            let s = self.hev.stats()
            let line = self.active?.remark ?? "?"
            let text = String(format: "memory %.1f MiB on %@, tx %.1f MiB rx %.1f MiB", mb, line, Double(s.txBytes) / 1_048_576, Double(s.rxBytes) / 1_048_576)
            if mb >= self.guardMB, Date().timeIntervalSince(self.lastGuardAt) > 45 {
                self.lastGuardAt = Date()
                self.log.warn(text + " — memory guard: restarting xray")
                self.restartXrayInPlace()
            } else if mb >= 38 {
                self.log.warn(text)
            } else if self.memoryTicks % 6 == 1 {
                self.log.info(text)
            }
        }
        t.resume()
        memoryTimer = t
    }

    // MARK: messages from the app

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            let request = (try? JSONDecoder().decode(TunnelRequest.self, from: messageData)) ?? TunnelRequest(cmd: "status")
            let answer: () -> Void = { completionHandler?(try? JSONEncoder().encode(self.statusReply())) }
            if request.cmd == "status" { self.engine?.noteWatched(); self.lastStatusAt = Date() }   // the app's chip is on screen: the line in use is kept fresh for it, and the app does its own fetches (3.1.0)
            switch request.cmd {
            case "probe", "ping":   // since 2.0.0 one thing: every line measured through the running core, the answer says what it did
                guard let engine = self.engine else { answer(); return }
                engine.pingAll { outcome in
                    var reply = self.statusReply()
                    reply.outcome = outcome
                    completionHandler?(try? JSONEncoder().encode(reply))
                }
            case "reload":      // the customer's own act — Refetch pressed, a link or a token just given: what it brought is taken now, as ever
                self.refusals = 0; self.fetchOff = nil      // the app's fetch was answered with lines: the tunnel may fetch by itself again
                self.reloadLines()
                answer()
            case "lines":       // 4.0.0: a fetch the app made by itself (on open, while searching, after a failover) brought other lines:
                self.refusals = 0; self.fetchOff = nil      // they wait for a quiet moment; another account or user id reloads now (linesArrived)
                self.linesArrived(cut: false, from: "the app's own fetch")
                answer()
            case "take":        // 4.0.0: the customer's own fetch brought nothing new: lines that wait from an earlier fetch are taken now
                self.refusals = 0; self.fetchOff = nil
                self.takeByHand()
                answer()
            case "reloadCut":   // another country (3.0.2): what the apps hold open is dropped with the reload
                self.refusals = 0; self.fetchOff = nil
                self.reloadLines(cut: true)
                answer()
            case "fetched":    // our link answered (2.1.2): the fresh advice is read, a line the box calls dead is checked with a pull
                self.refusals = 0; self.fetchOff = nil
                self.engine?.onFetched()
                answer()
            case "expired":    // the box said the subscription ended (2.1.2): nothing to look for until the link answers again
                self.engine?.onExpired()
                answer()
            case "measure":    // the Servers sheet (3.0.0): each address measured through the line in use (its probe inbound), one at a time, off this queue
                let urls = request.urls ?? []
                let port = (self.engine?.current ?? self.active?.id).flatMap { self.probePorts[$0] }
                DispatchQueue.global(qos: .userInitiated).async {
                    var out: [String: Int64] = [:]
                    if let port = port { for u in urls { out[u] = Probe(port: port, timeoutMs: 4_000).measureLine(url: u) } }
                    self.queue.async {
                        var reply = self.statusReply()
                        reply.measured = out
                        completionHandler?(try? JSONEncoder().encode(reply))
                    }
                }
            case "logTail":
                var reply = self.statusReply()
                reply.log = self.log.tail(lines: request.lines ?? 200)
                completionHandler?(try? JSONEncoder().encode(reply))
            default:
                answer()
            }
        }
    }

    private func statusReply() -> TunnelReply {
        var r = TunnelReply()
        let state = store.tunnelState
        r.state = active == nil ? "stopped" : "connected"
        r.lineId = active?.id
        r.lineName = active?.displayName
        r.lastProbeMs = state.lastProbeMs
        r.lastProbeAt = state.lastProbeAt
        r.footprintMB = state.footprintMB
        r.switchedTo = state.switchedTo
        r.switchedAt = state.switchedAt
        r.xrayVersion = state.xrayVersion
        r.searching = state.searching
        r.searchSaid = state.searchSaid
        r.outage = state.outage
        r.failoverAt = state.failoverAt
        r.expired = state.expired
        r.latencyMs = state.latencyMs
        r.latencyAt = state.latencyAt
        return r
    }
}
