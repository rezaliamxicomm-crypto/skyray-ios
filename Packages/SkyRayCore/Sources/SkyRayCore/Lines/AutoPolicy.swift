import Foundation

/// The rules of Auto — the same in both apps (the Android app's handler/AutoPolicy). The tunnel's Xray holds every
/// line of the subscription behind one balancer; the extension measures the lines through that core (AutoEngine) and
/// holds the balancer to the best, so a change of line moves new connections only and cuts nothing that is open. The
/// numbers here are the policy's defaults; the service's header X-Etha-Auto ("round=180,failed=900,idle=600,
/// margin=15,floor=25,stall=4,timeout=5,conc=8,fresh=600,search=60,sfetch=300,pace=1,cur=30,jitter=10,dwell=90,persist=2,cap=7200,warm=20,fover=1500,pull=128,pullcap=6,pullwin=15,alarm=0,calm=63,stallrate=16") replaces any of them on the next
/// fetch, so they change without a release (an engine that is running takes them when it next starts — but `alarm` and a
/// longer `stall` at once: the stall detector reads the stored policy again before it acts).
public struct AutoPolicy: Equatable, Codable {
    /// every line measured once in this long, one probe at a time (the trickle), while the tunnel is in use
    public var roundSec: Int = 180
    /// a line that failed its last probe is tried again this often instead
    public var failedRetrySec: Int = 900
    /// no traffic for this long: no rounds until traffic returns
    public var idleSec: Int = 600
    /// another line must beat the line in use by this share of its time…
    public var marginPct: Int = 15
    /// …and by at least this many ms, to take over
    public var floorMs: Int = 25
    /// bytes going out and none coming back for this long: the line in use and the best alternative are probed at once
    public var stallSec: Int = 4
    /// one probe request's window; a line that does not answer within it counts as failed
    public var probeTimeoutSec: Int = 5
    /// lines probed at once in a round (the first race and a "Ping all" measure every line at once)
    public var concurrency: Int = 8
    /// results younger than this are trusted at Connect
    public var freshSec: Int = 600
    /// no line answers (the Searching state): every line measured again this often, in use or not
    public var searchSec: Int = 60
    /// …and the subscription fetched again this often, for lines the box may have replaced
    public var searchFetchSec: Int = 300
    /// the first pass after Connect (and after a network change) goes best-known-first at this pace per probe, two at a
    /// time, so the whole picture is in hand within seconds without a burst
    public var firstPaceSec: Int = 1
    /// the line in use is probed again this often while the app is on screen (its chip is being looked at); otherwise its
    /// health is read from the traffic and it is probed once per pass like any line
    public var currentSec: Int = 30
    /// each step of the trickle is the pace give or take this share, so the probes are not metronomic
    public var jitterPct: Int = 10
    /// no latency-only move within this long of the last move (a failover ignores it)
    public var dwellSec: Int = 90
    /// a latency-only move needs the candidate ahead by the margin at this many consecutive pass ends (one when ahead
    /// by twice the margin)
    public var persistPasses: Int = 2
    /// a failed line's retry doubles from failedRetrySec at each failure up to this
    public var retryCapSec: Int = 7200
    /// a steady step of the trickle fires only while the radio is warm — bytes moved within this long — or the app is on
    /// screen; otherwise the phone sleeps and nothing is probed (the first pass, a network change and a wake are forced)
    public var warmSec: Int = 20
    /// the window of the failover probes (the line in use and the best alternative together): a dead line is left within it
    public var failoverMs: Int = 1500
    /// the pull (2.1.2): this many KB of the box's blob through a line — at Connect, on a stall whose HEAD passes, before a switch,
    /// when the box calls the line in use dead; a line that answers a HEAD and carries nothing fails it; 0 = never
    public var pullKb: Int = 128
    /// at most this many pulls in any hour
    public var pullCapPerHour: Int = 6
    /// a pull that has not finished within this long counts as not carrying
    public var pullWinSec: Int = 15
    /// the stall alarm: 0 never fires (the default), 1 on — the key `alarm` (4.0.0). 3.1.1 and 3.1.2 read `stallon`, which the
    /// box has held at 0 since 2026-12-02: their alarm set off a chain that cost customers their line (AutoCalm). This version
    /// ends that chain and does not read their key — and ships with its own alarm OFF, the box turning it on (`alarm=1`) for
    /// this version alone. In two days of the field it fired some 140 times per 100 hours of use, and nothing in the box's logs
    /// shows it shortening a real loss of line: a line in use that was left and did not answer again came about once in 100
    /// hours with the alarm and without, the standstill around it no shorter with it. What it is for — leaving within seconds
    /// a line that dies while the app is in the background, and the one way to notice a line that answers probes and carries
    /// nothing — is unproven, not disproven: it is switched on to find out, not shipped on. (This default is the one place
    /// that says so: the engine asks the rule armed and then the policy the last fetch brought.)
    public var alarmOn: Int = 0
    /// 4.0.0 — the box's way back: which of this version's line-keeping rules are in force (AutoCalm), as a sum. 1: a line left
    /// in a failover is judged before it is held as failed (off: held and reported at the move, as until 3.1.2). 2: nothing
    /// answers is looked at twice before it is a search (off: a search at the first sweep that finds no line). 4: other lines
    /// wait for a quiet moment (off: the tunnel reloads on them at once). 7, the default: all three; 0: the engine keeps its
    /// line as 3.1.2 did with its alarm off. Nothing here can be proved before phones run it — so each rule can be taken back
    /// from the box within the hour, without a release (`calm=<n>`; read again at each decision, so that the word reaches a
    /// tunnel that stays up).
    /// 4.0.2 — two more: 8 a failed test of the line in use is asked again while the phone's own bytes pass, 16 a line in use
    /// that answers stays (it is not left for one that answered sooner); 32 is Android's (a measurement the phone slept under
    /// is none — this app's SleepWatch since 4.0.0, with no switch). 63, the default: all of them. A box that knows the key up
    /// to 7 only (as it did when 4.0.2 was built) takes the new ones back together by sending `calm=7`, 4.0.0's own default.
    public var calm: Int = 63
    /// `calm` 1: a line left in a failover is judged before it is held as failed.
    public var judgeSlow: Bool { (calm & 1) != 0 }
    /// `calm` 2: nothing answers is looked at twice before it is a search.
    public var lookTwice: Bool { (calm & 2) != 0 }
    /// `calm` 4: other lines from the box wait for a quiet moment.
    public var linesWait: Bool { (calm & 4) != 0 }
    /// `calm` 8 (4.0.2): a failed test of the line in use is asked again while the phone's own bytes pass (AutoCalm.carried).
    public var askAgain: Bool { (calm & 8) != 0 }
    /// `calm` 16 (4.0.2): a line in use that answers stays — the sweep does not leave it for one that answered sooner.
    public var answeringStays: Bool { (calm & 16) != 0 }
    /// the slowest uplink the stall detector reckons with, kB a second (3.1.1): what the phone still holds gets this long to leave
    /// before its silence counts — 16 is 128 kbit/s. Lower: fewer alarms on slow uplinks, a dead line that was handed much is
    /// found later; higher: the other way. Nobody has measured the fleet's uplinks: the box can move it.
    public var stallRateKb: Int = 16

    public init() {}
    public init(roundSec: Int, failedRetrySec: Int, idleSec: Int, marginPct: Int, floorMs: Int, stallSec: Int,
                probeTimeoutSec: Int, concurrency: Int, freshSec: Int, searchSec: Int = 60, searchFetchSec: Int = 300,
                firstPaceSec: Int = 1, currentSec: Int = 30, jitterPct: Int = 10, dwellSec: Int = 90, persistPasses: Int = 2,
                retryCapSec: Int = 7200, warmSec: Int = 20, failoverMs: Int = 1500) {
        self.roundSec = roundSec; self.failedRetrySec = failedRetrySec; self.idleSec = idleSec; self.marginPct = marginPct
        self.floorMs = floorMs; self.stallSec = stallSec; self.probeTimeoutSec = probeTimeoutSec; self.concurrency = concurrency
        self.freshSec = freshSec; self.searchSec = searchSec; self.searchFetchSec = searchFetchSec
        self.firstPaceSec = firstPaceSec; self.currentSec = currentSec; self.jitterPct = jitterPct
        self.dwellSec = dwellSec; self.persistPasses = persistPasses; self.retryCapSec = retryCapSec
        self.warmSec = warmSec; self.failoverMs = failoverMs
    }

    public static let `default` = AutoPolicy()
    public static let stallMinUpBytes: Int64 = 2048
    /// a hand-over of this much between two samples, with the buffers already full, is the line taking bytes
    public static let stallFlowBytes: Int64 = 2048
    /// what the phone's own buffers between the core and the air are reckoned to hold at most
    public static let stallBufferBytes: Int64 = 2 * 1024 * 1024
    /// what was handed over this lately (seconds) may still be in those buffers, answered or not
    public static let stallLately: Double = 10
    /// the sampling's own second, not charged twice
    public static let stallTick: Double = 1
    /// the wait for what the phone holds is never longer than this (seconds), whatever the box's `stallrate`
    public static let stallDrainMax: Double = 180
    /// what the engine keeps: the longest `stall` (60 s), the longest wait, the look-back — held to that by a test
    public static let stallSamples = 256

    /// A traffic sample: the tunnel's packets up and down at a moment (the idle and warm clocks, the rate).
    public struct Sample: Equatable {
        public let at: Date
        public let up: Int64
        public let down: Int64
        public init(at: Date, up: Int64, down: Int64) { self.at = at; self.up = up; self.down = down }
    }

    /// Should new connections move from the line in use (its last time, -1 failed, 0 not measured) to the best line
    /// (bestMs > 0)? Yes when the line in use failed, or when the best is better by the margin — at least floorMs and
    /// at least marginPct of the line in use, both times `factor` (2 for "clearly better"). A line not measured yet
    /// keeps its connections until its own result is in.
    public func shouldSwitch(currentMs: Int64, bestMs: Int64, factor: Int64 = 1) -> Bool {
        if bestMs <= 0 { return false }
        if currentMs < 0 { return true }
        if currentMs == 0 { return false }
        let margin = max(Int64(floorMs) * factor, currentMs * Int64(marginPct) * factor / 100)
        return bestMs < currentMs - margin
    }

    /// The line new connections should take, or nil to stay: the lowest measured time (AutoSelect.best: an exact tie
    /// goes to the earlier line) when the line in use failed or is beaten by the margin; never while pinned, never
    /// without a measured line, and a line in use that is not among the candidates counts as failed.
    public func target(current: String?, candidates: [AutoSelect.Candidate], pinned: Bool) -> String? {
        if pinned { return nil }
        guard let best = AutoSelect.best(candidates) else { return nil }
        if best == current { return nil }
        guard let current = current else { return best }
        let currentMs = candidates.first { $0.id == current }?.delayMs ?? -1
        let bestMs = candidates.first { $0.id == best }!.delayMs
        return shouldSwitch(currentMs: currentMs, bestMs: bestMs) ? best : nil
    }

    /// One reading of the tunnel's TCP payload counters (HevTunnel.payload; Android's TProxyService.payload): `up`, what the phone's
    /// apps have sent, handed to the core; `down`, what the core has handed back for them; `answered`, what `up` read when payload
    /// last came back — or when the engine last forgave what waited (a verdict, a change of line, a search's end). `waiting` — what
    /// was sent since — is still without an answer. `at`: seconds on the engine's own clock.
    public struct StallSample: Equatable {
        public let at: Double
        public let up: Int64
        public let down: Int64
        public let answered: Int64
        public init(at: Double, up: Int64, down: Int64, answered: Int64) { self.at = at; self.up = up; self.down = down; self.answered = answered }
        public var waiting: Int64 { max(0, up - answered) }
        /// The same reading with nothing waiting: what the engine makes of its kept samples when it forgives.
        public var forgiven: StallSample { StallSample(at: at, up: up, down: down, answered: up) }
    }

    /// A stall (3.1.1): bytes have waited for an answer for stallSec — and for as long again as the phone itself may need to send
    /// them — and not one byte has come back. Over the samples (oldest first, a second apart):
    ///
    ///  - the run: the samples since anything last came back; nothing (much) waiting now is no stall;
    ///  - what the phone may still hold in its own buffers: what waits, or what was handed over in the last ten seconds (an answer
    ///    says the far end is there, not that the buffers are empty). The tunnel counts a byte when it hands it to the core, and
    ///    between the core and the air sit socket buffers that take a whole photo, or the first megabytes of an upload, in a
    ///    tenth of a second; the far end cannot answer what has not left the phone;
    ///  - hand-over that goes on although more than the buffers can hold (stallBufferBytes) is already held is the line taking
    ///    bytes: what waited before it has left the phone, and the run begins again there;
    ///  - the first sample of the run with stallMinUpBytes waiting has had stallSec plus the time the phone needs to send what it
    ///    holds NOW at the slowest uplink reckoned with (stallRateKb), the buffers' size at most: then it is a stall.
    ///
    /// So: requests that go unanswered after a quiet spell — a line cut mid-flow, new connections that never come up — are a
    /// stall stallSec and a fraction later; a photo or an upload gets the time its bytes need to leave; a burst after a quiet
    /// spell is none (its bytes have not waited); retries slower than that uplink do not hide a dead line (what waits only grows;
    /// unanswered bytes handed over faster than it, or megabytes sent again and again, put the verdict off — the probes find it). What it
    /// cannot tell: a far end that takes longer than that to answer while nothing else comes back; an upload on an uplink slower
    /// than the one reckoned with; a download cut while nothing is sent. Never with the box's `alarm` 0.
    ///
    /// Until 3.1.0 the rule compared two samples stallSec apart — "bytes up and none down between them", whenever in that
    /// window the bytes had left — and read the tunnel's packet counters, which count the tunnel's own TCP answers: every ACK to
    /// an app was "bytes back". That hid the rule's haste for TCP, so a line that carried nothing never read as a stall, and
    /// left the QUIC this config blocks to set it off. Its verifying pull found the line whole 99.3 % of 21,930 times (seven
    /// days to 2026-11-30) — twenty-two alarms a phone a day. (Android read its core's inbound counters: 44 of 44 whole.)
    public func stalled(_ samples: [StallSample], now: Double) -> Bool {
        guard alarmOn > 0, samples.count >= 2, let newest = samples.last, newest.waiting >= AutoPolicy.stallMinUpBytes else { return false }
        let last = samples.count - 1
        var start = last
        while start > 0, samples[start - 1].down == newest.down { start -= 1 }
        func held(_ i: Int) -> Int64 {
            var k = i
            while k > 0, samples[k - 1].at >= samples[i].at - AutoPolicy.stallLately { k -= 1 }
            return max(samples[i].waiting, samples[i].up - samples[max(k - 1, 0)].up)
        }
        var first = start
        if start < last {
            for j in (start + 1)...last where samples[j].up - samples[j - 1].up >= AutoPolicy.stallFlowBytes && held(j - 1) >= AutoPolicy.stallBufferBytes { first = j }
        }
        guard let waitingSince = (first...last).first(where: { samples[$0].waiting >= AutoPolicy.stallMinUpBytes }) else { return false }
        // …less the second the sampling itself costs (3 kB of requests are not made to wait a tick longer), three minutes at most
        let drain = min(max(0, Double(min(held(last), AutoPolicy.stallBufferBytes)) / Double(stallRateKb * 1024) - AutoPolicy.stallTick), AutoPolicy.stallDrainMax)
        return now - samples[waitingSince].at >= Double(stallSec) + drain
    }

    /// The header's "key=value" list over base: unknown keys ignored, each value clamped to its range, a value that is
    /// no number ignored; nil or blank leaves base as it is.
    public static func parse(_ header: String?, base: AutoPolicy = .default) -> AutoPolicy {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return base }
        var p = base
        for part in header.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2, let v = Int(kv[1].trimmingCharacters(in: .whitespaces)) else { continue }
            switch kv[0].trimmingCharacters(in: .whitespaces).lowercased() {
            case "round": p.roundSec = min(max(v, 30), 3600)
            case "failed": p.failedRetrySec = min(max(v, 30), 7200)
            case "idle": p.idleSec = min(max(v, 60), 7200)
            case "margin": p.marginPct = min(max(v, 0), 90)
            case "floor": p.floorMs = min(max(v, 0), 2000)
            case "stall": p.stallSec = min(max(v, 3), 60)
            case "timeout": p.probeTimeoutSec = min(max(v, 2), 30)
            case "conc": p.concurrency = min(max(v, 1), 64)
            case "fresh": p.freshSec = min(max(v, 0), 86400)
            case "search": p.searchSec = min(max(v, 15), 600)
            case "sfetch": p.searchFetchSec = min(max(v, 60), 3600)
            case "pace": p.firstPaceSec = min(max(v, 1), 30)
            case "cur": p.currentSec = min(max(v, 10), 300)
            case "jitter": p.jitterPct = min(max(v, 0), 50)
            case "dwell": p.dwellSec = min(max(v, 0), 3600)
            case "persist": p.persistPasses = min(max(v, 1), 10)
            case "cap": p.retryCapSec = min(max(v, 60), 86400)
            case "warm": p.warmSec = min(max(v, 5), 600)
            case "fover": p.failoverMs = min(max(v, 500), 10000)
            case "pull": p.pullKb = min(max(v, 0), 256)
            case "pullcap": p.pullCapPerHour = min(max(v, 0), 60)
            case "pullwin": p.pullWinSec = min(max(v, 5), 60)
            case "alarm": p.alarmOn = min(max(v, 0), 1)       // 4.0.0; `stallon` is 3.1.x's and is not read
            case "calm": p.calm = min(max(v, 0), 63)          // 4.0.0: the box's way back for the line-keeping rules (4.0.2: more of them)
            case "stallrate": p.stallRateKb = min(max(v, 4), 1024)
            default: break
            }
        }
        return p
    }
}
