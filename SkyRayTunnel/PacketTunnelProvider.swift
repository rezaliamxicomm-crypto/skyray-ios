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
/// was in the background (iOS's refresh). Both only while the app is not asking for the status (then the app does them),
/// the fetch only while the footprint is below fetchCeilingMB, and neither while the phone sleeps (the engine's clock
/// stops with it): nothing here runs while a line carries.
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
    private var fetching = false
    private var lastStatusAt = Date.distantPast      // the app last asked for the status then: while it asks, it is on screen and fetches by itself
    private var tunnelFetches = 0
    private var fetchSkips = 0
    private var peakMB = 0.0
    private var runningFingerprint: String?          // LineReport.fingerprint of the lines Xray holds: the stored set is compared with it

    // MARK: lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            self.stopping = false
            guard let snapshot = self.store.loadSnapshot(), !snapshot.lines.isEmpty else {
                self.log.error("start: no subscription"); completionHandler(TunnelError.noSubscription); return
            }
            self.lines = snapshot.lines.sorted { $0.order < $1.order }
            self.runningFingerprint = LineReport.fingerprint(self.lines)
            AppLog.shared = self.log                 // the shared fetch (3.1.0) writes its lines into the tunnel's log here
            self.fetching = false; self.tunnelFetches = 0; self.fetchSkips = 0; self.peakMB = 0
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
                                                       $0.searching = nil; $0.outage = nil; $0.failoverAt = nil; $0.latencyMs = nil; $0.latencyAt = nil; $0.expired = nil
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
            self.engine?.stop(); self.engine = nil
            self.memoryTimer?.cancel(); self.memoryTimer = nil
            self.pathMonitor?.cancel(); self.pathMonitor = nil
            self.hevLock.lock(); let hevUp = self.hevRunning; self.hevLock.unlock()
            if hevUp { self.hev.stop() }      // hev's quit waits for ever when hev has already ended (its event fds are closed)
            try? LibXrayBridge.stopXray()
            self.active = nil
            self.store.updateTunnelState { $0.activeLineId = nil; $0.startedAt = nil; $0.searching = nil; $0.outage = nil; $0.latencyMs = nil }
            self.log.info("tunnel down: reason \(reason.rawValue)")
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        queue.async { self.engine?.pause(); completionHandler() }
    }

    override func wake() {
        queue.async { self.engine?.resume() }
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
                                network: networkSignature, hint: hint,
                                traffic: { [weak self] in
                                    let s = self?.hev.stats()
                                    return (up: Int64(s?.txBytes ?? 0), down: Int64(s?.rxBytes ?? 0))
                                },
                                onSwitch: { [weak self] member, reason in self?.lineChanged(to: member, reason: reason) })
        engine.onWantFetch = { [weak self] reason in self?.tunnelFetch(reason: reason) }   // 3.1.0: no line answers, or a dead line was left
        self.engine = engine
        engine.start()
    }

    // MARK: the tunnel's own fetch (3.1.0)

    /// The app asked for the status within the last seconds: it is on screen, sees the same state and fetches by itself.
    private var appIsWatching: Bool { Date().timeIntervalSince(lastStatusAt) < 15 }

    /// The engine wants the subscription fetched again. Made here, by the tunnel's own process, unless the app is on screen,
    /// a fetch is already out, the phone's code is not in the App Group yet, or the footprint is too near the limit — in
    /// each of those the engine is told that no fetch was made and asks again in its own time (SearchFetch).
    private func tunnelFetch(reason: String) {
        guard !stopping, let engine = engine else { return }
        if appIsWatching || fetching { engine.fetchDone(reason: reason, answered: nil); return }
        guard let code = store.deviceCode, !code.isEmpty else {
            log.warn("fetch (\(reason)): this phone's code is not in the App Group yet (the app has not been opened since the update): left to the app")
            engine.fetchDone(reason: reason, answered: nil)
            return
        }
        // the fetch names this build's version to the box, which refuses an old one with its own word — and that word marks the
        // subscription as ended: never fetch as a version the bundle does not state
        guard SubscriptionImporter.userAgent != Etha.userAgent(version: "0") else {
            log.error("fetch (\(reason)): the extension's bundle states no version: no fetch from here")
            engine.fetchDone(reason: reason, answered: nil)
            return
        }
        let mb = MemoryFootprint.currentMB()
        guard mb < fetchCeilingMB else {
            fetchSkips += 1
            let skipped = fetchSkips
            store.updateTunnelState { $0.fetchSkips = skipped }
            log.warn(String(format: "fetch (%@): not made, memory %.1f MiB is too near the limit", reason, mb))
            engine.fetchDone(reason: reason, answered: nil)
            return
        }
        fetching = true
        tunnelFetches += 1
        let made = tunnelFetches
        store.updateTunnelState { $0.tunnelFetches = made }
        log.info(String(format: "fetch (%@): the tunnel fetches the subscription by itself, memory %.1f MiB", reason, mb))
        let importer = SubscriptionImporter(store: store, deviceCode: code, insideTunnel: true)
        Task.detached(priority: .utility) { [weak self] in
            var answered = true          // the box answered: its lines, or its own word
            var expired = false
            var failure = ""
            do {
                _ = try await importer.refresh()
            } catch SubscriptionImporter.FetchError.network {
                answered = false; failure = "no way reached the box"
            } catch SubscriptionImporter.FetchError.expired {
                expired = true; failure = "the box says the subscription ended"
            } catch {
                failure = "\(error)"
            }
            let wasAnswered = answered, wasExpired = expired, why = failure
            self?.queue.async { self?.tunnelFetched(reason: reason, answered: wasAnswered, expired: wasExpired, failure: why) }
        }
    }

    /// The tunnel's fetch ended: the engine paces its next call by whether the box answered; other lines → Xray reloads on them
    /// (the engine that starts measures the new ones first); the same lines → the engine reads the fresh advice.
    private func tunnelFetched(reason: String, answered: Bool, expired: Bool, failure: String) {
        fetching = false
        guard !stopping else { return }
        log.info(String(format: "fetch (%@): %@, memory %.1f MiB", reason, failure.isEmpty ? "answered" : failure, MemoryFootprint.currentMB()))
        engine?.fetchDone(reason: reason, answered: answered)
        if expired { engine?.onExpired(); return }
        guard answered, failure.isEmpty else { return }
        if store.linesChanged {
            let cut = store.exitMoved
            store.linesChanged = false; store.exitMoved = false   // done here: the app has nothing left to tell the tunnel when it opens
            log.info("fetch (\(reason)): the box sent other lines: reloading on them")
            reloadLines(cut: cut)
        } else {
            engine?.onFetched()
        }
    }

    /// The stored lines are not the ones Xray holds: a fetch stored them while nobody told the tunnel — iOS's background
    /// refresh, which runs the app without its screen (until 3.0.2 they waited for the app to be opened). Looked at every
    /// fifteen seconds beside the memory log, only while the app is not on screen (on screen it sends the reload itself).
    private func loadStoredLinesIfNew() {
        guard !stopping, !fetching, !appIsWatching, let stored = store.linesFingerprint, let running = runningFingerprint, stored != running else { return }
        let cut = store.exitMoved
        store.linesChanged = false; store.exitMoved = false
        log.info("the stored lines are not the ones the tunnel holds (a fetch made while the app was not on screen): reloading on them")
        reloadLines(cut: cut)
        runningFingerprint = stored                               // whatever the reload made of them: looked at once, never in a loop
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
        let keep = fresh.first { $0.id == engine?.current } ?? fresh.first { $0.id == active?.id } ?? fresh[0]
        engine?.stop(); engine = nil
        lines = fresh
        runningFingerprint = LineReport.fingerprint(fresh)
        let missing = lines.filter { probePorts[$0.id] == nil }
        if !missing.isEmpty {
            let ports = (try? LibXrayBridge.getFreePorts(missing.count)) ?? missing.indices.map { Etha.probePortFallback + 64 + $0 }
            for (line, port) in zip(missing, ports) { probePorts[line.id] = port }
        }
        reasserting = true
        let hevDown = cut ? stopHevForCut() : false
        try? LibXrayBridge.stopXray()
        do {
            try startXray(on: keep)
        } catch {
            reasserting = false
            log.error("reload on \(keep.remark) failed: \(error)")
            cancelTunnelWithError(error)
            return
        }
        if hevDown { startHev() }
        reasserting = false
        store.updateTunnelState { $0.results = nil; $0.lastRoundAt = nil; $0.searching = nil; $0.expired = nil }
        startEngine(on: keep, policy: AutoPolicy.parse(snapshot.info.autoPolicy), hint: Hint.parse(snapshot.info.hint))
        log.info("reload: xray restarted on \(fresh.count) lines, on \(keep.remark)" + (cut ? (hevDown ? "; hev restarted: what was open is dropped" : "; hev was not restarted here (not running, or slow to end)") : ""))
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

    private func startMemoryLog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let mb = MemoryFootprint.currentMB()
            if mb > self.peakMB { self.peakMB = mb }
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
            case "reload":
                self.reloadLines()
                answer()
            case "reloadCut":   // another country (3.0.2): what the apps hold open is dropped with the reload
                self.reloadLines(cut: true)
                answer()
            case "fetched":    // our link answered (2.1.2): the fresh advice is read, a line the box calls dead is checked with a pull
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
        r.outage = state.outage
        r.failoverAt = state.failoverAt
        r.expired = state.expired
        r.latencyMs = state.latencyMs
        r.latencyAt = state.latencyAt
        return r
    }
}
