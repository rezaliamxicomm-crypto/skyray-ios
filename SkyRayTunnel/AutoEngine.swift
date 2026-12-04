import Foundation
import SkyRayCore
import SkyRayXray

/// SkyRay's Auto in the extension — the same design as the Android service's EthaAuto (2.1). The tunnel's Xray holds
/// every line of the subscription behind one random balancer (XrayConfigBuilder.autoConfig); this holds the balancer to
/// one line (libXray's balancer override through the API inbound) and measures the lines through that same Xray — a
/// loopback HTTP inbound per line, two HEAD requests to the box's own probe target down one kept-alive connection, the
/// smaller time kept. The rules are the pure objects': AutoSchedule (when), AutoDecision (whether to move), LineHealth
/// (what is known of each line on this network), AutoPolicy (the numbers), Hint (the box's advice):
///
///   - no bursts: after Connect the line in use is probed first (its number on the chip within a second), then the
///     first pass — every other line, two at a time, a step a second, best-known first (this network's memory, else the
///     box's hint, else the subscription's order); then the steady trickle, one probe per roundSec/N over the lines that
///     can be probed (the line in use among them), give or take the jitter, only while the radio is warm (bytes moved
///     within warmSec) or the app is on screen (status requests); the line in use also every currentSec while on screen;
///     a pass ended — by its last probe or by a tail of lines waiting their retry — is a decision and a report;
///   - moves (AutoDecision): the first pass corrects a cold pick once, for a line clearly better; steady state moves only
///     for a lead that persists over two pass ends (or is twice the margin), never within the dwell; a manual test by
///     the margin alone. A change of line moves new connections only and cuts nothing that is open;
///   - failover (3.1.0): a stall (the phone's apps sent bytes and none came back for stallSec — read from the tunnel's own
///     TCP payload counters since 3.1.1, AutoPolicy.stalled) or a failed full-window probe of the line in use
///     probes it together with up to three backups in other ranges (Backups) within failoverMs; the line in use
///     answering means nothing happens (and the alarm rests for a minute; after a stall it is pulled first); it failing
///     and a backup answering moves new connections at once — the fastest that answered, pulled after the move, the next
///     one when it carries nothing, back to the line they came from when none carries; no backup answering: every line at
///     once within sweepTimeoutMs (twelve at most), the lines just tried against the fallback target beside it; then
///     Searching. The short windows condemn nobody. A line that still answers is left only for one that is proved to carry
///     first; a line whose pull failed is not taken, and its HEAD answer not believed, for a minute. One quiet fetch follows
///     a failover — the app's when it is on screen, the tunnel's own when it is not. Until 3.0.2: one alternative, then one
///     more, then Searching;
///   - sleep (3.1.2): a measurement or a pull the phone slept under is no measurement (SleepWatch: a sleep was announced, or
///     the wall clock ran ahead of the awake clock) — its time limits ran out in the dark, on lines that were never really
///     asked. measureOnce answers it with nil and pull with `.slept`: nothing is recorded, nothing is held against a line,
///     and no failover, no move by latency and no search is built on it. What becomes of the asker: a trickle step, the probe
///     of the line in use and the lines a fetch brought stay due; a search's rotation moves past the step's lines, the next
///     step due at once; a failover, a sweep, a second look and the question before a search are dropped — the probe of the
///     line in use that follows the wake (asked for again where a probe is voided on an awake phone, outside a search) stands in for
///     them, and it takes a line whose pull has just failed as failed; the Connect pull and the pull on the box's advice
///     stay owed; a confirmation waits for the link's next answer; and an answer of the link from before a sleep — or to a
///     call of the engine's own made before one — tells the box nothing: where the box has not been told yet the lines are
///     looked at all the same. Until 3.1.1 the time limits that ran out in the dark read as failures like any other;
///   - a failed line backs off (15 → 30 → 60 → 120 min) and the memory of the network is kept across sessions
///     (SkyRayStore.lineHealth); a network change loads the new network's memory intact (leaving a dead line for its
///     known-good one at once) and restarts the first pass in 15 s; the same network coming back forgives every line;
///     idle, nothing runs; traffic returning probes the line in use once;
///   - Searching (nothing answers: every line failed or waits its retry, the line in use among the failed): every line
///     in turn, two at a time, each once per searchSec, three times slower when the box says the network blocks
///     everything, only warm or on screen after ten minutes; no failure is held against a line meanwhile, and leaving
///     forgives them all; the subscription is fetched again at once and then as SearchFetch says: by the app when it is on
///     screen, by the tunnel itself when it is not (3.1.0; `onWantFetch`, PacketTunnelProvider.tunnelFetch — until 3.0.2 a
///     cut iPhone waited for its owner to open the app). The pace of those calls is the provider's (FetchPacing): it
///     outlives the engine, which is replaced at every reload. The engine that starts on the lines such a fetch brought
///     puts new connections on the first new line and measures the new lines before anything else.
///     "No line answers" is the phone's own network far more often than its lines (a lift, the metro): the search's first
///     report names the line in use alone, as before 3.1.0. Only when the link has ANSWERED — the phone's own network is
///     alive at that moment — are all lines measured once more, at once (confirm); if none answers then, the box is told
///     that every line failed, in a second call at once, and answers that with lines in other ranges;
///   - the box's probe target, the fallback only while the target answers nobody (one probe of the line in use against
///     the fallback decides before Searching; every tenth probe while on the fallback is a scout back);
///   - what is measured goes to the App Group as it lands (the chip), every pass as the report the next fetch carries to
///     the box (TunnelState.lineReport, the header X-Etha-Lines) with the best five-second download rate seen on the
///     line in use during the pass — the passive throughput figure the box's ranking folds in.
///
///   - the pull (2.1.2): a line is judged by bytes where a ping would lie — pullKb KB of the box's blob through the line
///     (Probe.pull: a Range request inside a CONNECT tunnel to the line's inbound), at Connect on the line the first pass
///     picked (c), when the stall watch fired and the line's HEAD still passed (s: a line the network has soft-killed answers
///     a HEAD and carries nothing — until 2.1.1 that was a "false alarm" and a minute's rest on the dead line), on a candidate
///     (w: before the switch while the line in use still answers, right after it when the line in use has failed — 3.1.0),
///     and on the line in use when a fetch brings the box's word that it is dead for this network (h:
///     the phone's own evidence wins — a line that carries stays); never in the trickle; at most pullCapPerHour an hour; every
///     pull rides the report header until a fetch has carried it to the box (p=). A pull whose bytes stop, or that gets no answer, condemns the line like a failed
///     probe; one that runs out of its window with bytes still coming is a slow line that carries — never condemned for its
///     speed, but the best alternative is pulled at once and takes over when it carries every byte within the window (a slow
///     alternative leaves things as they are);
///   - the box's word that the subscription ended (a signed 403 on the app's fetch, onExpired): nothing is probed until a
///     fetch answers again (onFetched; a renewal is the same link), the state says "expired".
///
///   - 4.0.0 — what keeps a phone on its line (AutoCalm has the field's figures behind it; the Android engine holds the same
///     rules). Where the lines above say otherwise, this holds:
///       · leave fast, judge slow: a failover still moves new connections within failoverMs, but the line left is no longer
///         held as failed on that window's word. When the line taken has answered and carried (the phone's own network works),
///         the line left is asked once more, alone, with the full window (judge): silent then, it failed — held, reported as
///         "failover", the quiet fetch; answering, it was a moment — nothing held, reported as "stall", no fetch. A line whose
///         own bytes stopped in a pull needs no second question; a proof the phone slept under asks none (nothing is held);
///       · nothing answers is looked at twice, and is not yet "the lines failed": a sweep that finds no line holds its verdict
///         and every line is asked once more secondLook on (hold); only then does a search begin. In it the line in use goes
///         into the first report as a note, held as failed only when its bytes stopped (silent); the app is told of the search
///         at once (its own fetches follow it) and the SCREEN once it has lasted searchShownAfter or the link has answered and
///         no line has (TunnelState.searchSaid). A verdict held across a change of network is dropped (the first pass runs);
///       · other lines wait for a quiet moment: the provider no longer reloads on another set at once (PacketTunnelProvider.
///         linesArrived) — it hands them to this engine (linesWait), which asks for the reload (onTakeLines) at a quiet moment,
///         or in a search once the link has answered and no line of the set held does (confirm), or once the search has lasted
///         pendingInSearch. Another country, another account or another user id reloads at once, as before;
///       · quiet is the engine's own watching (quietSince: begun again at every byte, at every wake and at every gap in the
///         watching, so no reload is timed by a sleep or lands on the moment the phone is picked up). The extension cannot see
///         the screen. What stands for "the screen is off" here: SkyRay itself is not on screen (no status asked for
///         watchedFor) — then quietApply without a byte is enough, because a reload here restarts Xray in place: what is open
///         runs on, nothing shows in the app the customer is in, and only SkyRay's own screen says "Connecting…". With SkyRay
///         on screen: quietAwake;
///       · one answer is not a verdict: after a stall alarm new connections leave the line in use at once only when two of the
///         three backups answered; with one, the line in use is asked once more, alone (AutoCalm.othersClearlyAnswer);
///       · in a search the lines that wait are the rescue: they are left waiting only for a line of the set held that is proved
///         to carry (heldLineCarriesOrTakeNew) — a probe's answer is not that;
///       · a wake: the first probe is asked at once, as in 3.1.2 — what it may get wrong while the radio wakes is met by the second
///         look; a verdict held across a sleep is kept and looked at secondLook after the wake; a second look the phone slept
///         under is taken again;
///       · the box's way back (AutoPolicy.calm, the key `calm`): each of the three rules that change what the engine does — the
///         judge, the second look, the lines that wait — can be taken back from the box within the hour, without a release;
///       · the stall alarm has a key of its own, `alarm` (AutoPolicy.alarmOn), and ships OFF: the box turns it on for this version
///         alone when it is to be tried (it holds `stallon` at 0 for 3.1.1 and 3.1.2). Everything above holds with it on or off —
///         the failover is set off by a failed probe of the line in use as well, as in every version.
///
///   - 4.0.2 — a failed test is not yet a failed line (AutoCalm has the field's figures: three moves in four were not one):
///       · asked again while bytes come back: the line in use found no answer in its full window, and in that window the
///         tunnel handed the phone's apps bytes back (backSince, AutoCalm.carried) — it is asked once more, alone, with the
///         full window, BEFORE the failure is recorded, shown, reported or decided on (askAgain); it answers: the step reads
///         as if the first test had. One second question for a run of failures, not one per test — so no wake has to be
///         longer than it had to be before;
///       · the pass's end no longer gets ahead of the failover: a line in use that failed the pass's last step used to be left
///         at once by the steady decision — no race, no judgment of the line left (stepDone says how);
///       · a line in use that answers stays: the sweep no longer leaves it for a line that answered sooner (sweptOn);
///       · the two rules have their bits in `calm` (8, 16), and what they did rides to the box in the report's `k` — totals
///         since this engine started, with the second it started (calmK, calmSince).
///
/// Nobody picks a line by hand any more (2.0.0): the customer sees no line name, only the latency.
/// All state lives on the provider's queue; the measurements themselves run off it and come back to it.
/// What outlives an engine (3.1.0): the tunnel reloads on other lines and makes a new engine, and the pace of a search's calls —
/// with the gap between a failover's quiet fetches — must not begin anew with it: fetch, reload, search, fetch at once, for as
/// long as the box keeps sending other lines (the independent audit). Held by the provider, handed to every engine; touched on
/// the provider's queue only.
final class FetchPacing {
    var search = SearchFetch()
    var lastSearchFetchAt: Double = -1_000_000
    var lastFailoverFetchAt: Double = -1_000_000
    var pullTimes: [Double] = []              // when the pulls of the last hour were made: the budget (2.1.2), not begun anew by a reload
    /// 4.0.0: when an engine whose search the screen had been told of was stopped (a reload on other lines): the engine that starts
    /// on them and finds that they do not answer either goes on saying it — the same outage is not hidden again.
    var saidLeftAt: Double = -1_000_000
}

final class AutoEngine {
    struct Line {
        let id: String
        let remark: String
        let order: Int
        let probePort: Int
        var server: String? = nil                  // the line's address: the failover's backups come from other ranges (3.1.0)
        var label: String { LineReport.label(remark) ?? remark }
    }

    private let queue: DispatchQueue
    private let store: SkyRayStore
    private let log: RingLog
    private let lines: [Line]
    private let policy: AutoPolicy
    // 4.0.0: the alarm ships off and the box turns it on. The tick asks the rule itself (armed), then the policy the last fetch
    // brought: so the box's `alarm=1` reaches a tunnel that stays up, as its `stallon=0` reached 3.1.1's
    private let stallRule: AutoPolicy
    private let apiPort: Int
    private let traffic: () -> (up: Int64, down: Int64)            // the tunnel's packets: the idle and warm clocks, the rate
    private let payload: () -> (up: Int64, down: Int64, answered: Int64)   // the sessions' TCP payload (3.1.1): the stall detector's
    private let onSwitch: (Line, String) -> Void
    private let measureQueue = DispatchQueue(label: "com.allion.skyray.tunnel.measure", attributes: .concurrent)
    private let idOf: [String: String]            // label → id

    private(set) var current: String
    private var results: [String: Int64] = [:]
    private var colds: [String: Int64] = [:]       // id → the connect time of the last probe: its first request, handshakes and all (2.1.1)
    private var firstReading = false               // the line in use has answered once since Connect; before that the chip stays "Connecting…"
    private var earlyRetried = false               // the first probe after Connect failed and was given a second try
    private var startedAt: Double = 0
    private var lastPassWall = Date()              // when the whole picture was last measured (a pass end); wall time: the clock sleeps with the phone
    private var schedule = AutoSchedule()
    private var decision = AutoDecision()
    private var health: LineHealth
    private var network: String
    private var hint: Hint?
    private var samples: [AutoPolicy.Sample] = []
    private var stallSamples: [AutoPolicy.StallSample] = []        // 3.1.1: what the apps sent, what came back, what still waits (HevTunnel.payload)
    // what the tunnel's TCP "sent" counter read when the engine last forgave what waited — a verdict, a change of line, a search's
    // end, a start, a wake. The tunnel forgets waiting bytes only when payload comes back; the engine must, or the same bytes raise
    // the alarm again after every rest. nil: the next reading is the mark.
    private var stallFloor: Int64?
    private var lastTcpUp: Int64 = 0
    private var rateSamples: [(at: Double, down: Int64)] = []
    private var passRateKbps: Int64 = 0
    private var lastTrafficAt: Double
    // 4.0.0: since when the engine has WATCHED the tunnel carry nothing (AutoCalm.applyNow). Begun again at every byte, at every
    // wake and at every gap in the watching — read from the wall clock, for this engine's own stands still while the phone
    // sleeps: a phone that slept was quiet, but the moment it wakes is the moment somebody picks it up, and no reload for
    // other lines is timed by the sleep
    private var quietSince: Double = AutoEngine.mono()
    private var lastWatchWall: TimeInterval = Date().timeIntervalSince1970
    private var wasInUse = true
    private var stallQuietUntil: Double = 0
    private var watchedAt: Double = -1_000
    private var timer: DispatchSourceTimer?
    private var timerSuspended = false
    private var measuring = false
    private var paused = false
    private var sleeps = 0                         // 3.1.2: how often the phone has gone to sleep under this engine (SleepWatch)
    private var stopped = false
    private(set) var searching = false
    private var movedInPass = false
    private var movedWhileSearching = false
    private var probedSinceReport = Set<String>()
    private var noted = Set<String>()              // lines whose -1 in results is a note for the report, not a failure held against them (3.1.0)
    private var startNew: [Line] = []              // the tunnel reloaded on lines a search's fetch brought: they are measured first (3.1.0)
    private let pacing: FetchPacing                // when the subscription is fetched again while searching (3.1.0): the provider's, it outlives this engine
    private var fetchOut = false                   // a fetch the engine asked for has not ended yet
    private var fetchEpisode: Int?                 // the search that call belongs to (SearchFetch.started)
    private var searchFetchBefore: Double = -1_000_000   // the last search call before the one that is out (put back when no fetch is made)
    private var pullFailedAt: [String: Double] = [:]   // lines whose pull failed, and when: for pullFailedFor such a line is not taken and its HEAD answer is no answer
    private var confirmDue = false                 // our link answered while searching: the lines are measured once more before the box is told more
    private var confirmSince: SleepWatch?          // 3.1.2: …and since when that answer stands: one from before a sleep says nothing of the phone's network now
    private var fetchSince: SleepWatch?            // 3.1.2: when the engine's own call was made — its answer may have come before a sleep and be handed over after it
    private var markedAt: Double = -1_000_000      // when the search's mark was last written
    private var linesPending = false               // 4.0.0: other lines have come and the tunnel still runs on the ones it started with — they wait for a quiet moment (AutoCalm.applyNow)
    private var takeAskedAt: Double = -1_000_000   // …and when the provider was last asked to reload on them (it cannot while a fetch of its own is out)
    private var waitAskedAt: Double = -1_000_000   // 4.0.0: when the stored policy was last asked whether lines are to wait at all (`calm`)
    private var searchSaid = false                 // 4.0.0: the screen has been told of this search (AutoCalm.shown; TunnelState.searchSaid)
    // 4.0.0: when THIS search was entered, on the wall clock (searchingFor). The ten-minute gate counts from the search's first beginning
    // (AutoSchedule.searchingSince: a search resumed within two minutes of the last one's end is the same search to the box's
    // calls) — but the screen's grace and the rule for lines that wait ask how long nothing has answered NOW: on a network that
    // drops again and again (the metro) every gap is a new one, not only the first (the independent review's finding)
    private var searchEnteredWall: TimeInterval = 0
    private var searchEnteredAt: Double = 0        // …and on the engine's own clock, which stands still in sleep: the screen's grace is counted in awake seconds
    // 4.0.0 — nothing answers is looked at twice (AutoCalm.secondLook). When a sweep finds no line, nothing is called a search yet:
    // the verdict is held, the tick asks every line once more three seconds on, and only when that finds nothing too does the
    // search begin (its report, its call to the box, its word to the app and on the screen)
    private var silentAt: Double = 0               // when a sweep found no line and held its verdict; 0: nothing is held
    private var silentReason = ""                  // …and what had set that sweep off
    private var silentRearmed = false              // a held verdict's look has been put off once by a wake: not again
    /// 4.0.0: the moment has come for the lines that wait — the provider reloads on them, and this engine is replaced by the reload.
    var onTakeLines: (() -> Void)?
    /// A measurement of many lines at once has ended (the sweep, the confirmation, the new lines): the provider reads the footprint.
    var onMeasured: (() -> Void)?
    /// The phone's own network is gone (the tunnel's path monitor; 3.1.1). Nothing is decided on it here: every report made
    /// until a network is back says so (`net=0`), so that the box can tell a phone in a lift from one whose lines have died.
    var networkDown = false {
        didSet {
            // a search usually begins seconds before the system gives the network up: the report it made then said "a network"
            // and would ride the next fetch so. While searching, the report that is kept is told.
            guard networkDown, !oldValue, searching, !stopped, let kept = store.tunnelState.lineReport else { return }
            let told = LineReport.netGone(kept)
            if told != kept { store.updateTunnelState { $0.lineReport = told } }
        }
    }
    /// The engine wants the subscription fetched ("search": no line answers; "failover": a dead line was left). The provider
    /// makes the fetch itself unless the app is on screen (then the app does), and answers with fetchDone (3.1.0).
    var onWantFetch: ((String) -> Void)?
    private var probesThisPass = 0
    private var searchSteps = 0
    private var pulls: [LineReport.Pull] = []         // the pulls not yet carried to the box by a fetch
    private var reportedPulls = 0                     // how many of them (the oldest) the stored report header carries
    private var lastPull: (id: String, at: Double, carries: Bool)?   // the line last pulled, when, and whether it carried
    private var connectPullDue = true                 // the Connect pull: once after Connect, once after a network change
    private var expired = false                       // the box said the subscription ended: nothing to look for until a fetch answers again
    private var recentCurrent: [(ms: Int64, at: Double)] = []   // the line in use's last good readings: the chip shows the best within steadyWindow (2.1.3)
    private var deadPulledFor: Hint?                  // the advice the line in use was last judged against (once per advice)
    // 4.0.2 — what the two rules did since this engine started, for the report's `k`: [0] failed tests of the line in use asked
    // again, [1] of them the times the line answered and stayed, [2] sweeps in which the line in use answered and stayed although
    // another line had answered sooner. Totals, sent with every report together with the second this engine started (calmSince):
    // the box takes the last it holds of each start, so a report that is carried twice, or never, miscounts nothing (what an
    // engine counted after its last report goes with it)
    private var calmK = [0, 0, 0]
    private var calmSince: Int64 = 0
    private var askedAgain: String?                   // 4.0.2: the line that has had its second question in this run of failures (askAgain) — an answer of it, a move or another network ends the run

    private static let tick: TimeInterval = 1
    private static let samplesKept = 32
    private static let stallProbeGap: Double = 10
    private static let stallFalseAlarmRest: Double = 60
    private static let stallAfterSwitch: Double = 20     // the detector rests this long after a start, a change of line, a search's end
    private static let sampleGap: Double = 3             // a tick this late was a held queue: the detector's samples begin again
    private static let stallForgetGap: Double = 30       // …and one this late was a sleep: what waited before it is forgiven
    private static let networkSettle: Double = 5         // 15 until 2.1.0; Connect itself no longer counts as a change
    private static let startDelay: Double = 2            // the first probe after Connect waits for the tunnel to settle
    private static let earlyRetryWindow: Double = 10     // a first probe that fails within this gets one more try…
    private static let earlyRetry: Double = 1            // …a second later, nothing held against the line
    private static let stalePass: TimeInterval = 600     // the phone woke with a picture older than this: the quick pass again
    private static let phase1GraceMs = 2500              // phase two of a measurement starts this long after its start at the latest
    private static let watchedFor: Double = 15
    private static let rateWindow: Double = 5
    private static let rateMinBytes: Int64 = 256 * 1024
    private static let firstPassTimeoutSec = 3
    private static let pullHour: Double = 3600           // the pull budget's window (2.1.2)
    private static let pullFresh: Double = 60            // a line pulled within this is not pulled again at Connect
    private static let steadyWindow: Double = 90         // the chip shows the best reading of the line in use within this (2.1.3)
    private static let steadyKept = 5
    private static let backups = 3                        // the failover probes the line in use with this many other lines (3.1.0)
    private static let sweepTimeoutMs = 3_000             // every line at once: a line that says nothing in this long is no way out now
    private static let maxAtOnce = 12                     // …and never more lines than this in one measurement (the extension's memory)
    private static let searchFirstStep: Double = 3        // a search that began with every line measured takes its first step this much later
    private static let markEvery: Double = 20             // the search's mark is written again this often
    private static let pullIdleMinMs = 4_000              // a pull's bytes may pause this long whatever stallSec says (the box may send 3: the alarm, not the proof)
    private static let pullFailedFor: Double = 60         // a line whose pull failed is not believed by its HEAD for this long
    private static let failoverFetchGap: Double = 600     // one quiet fetch after a failover, at most one in ten minutes
    private static let takeAskGap: Double = 5             // 4.0.0: the provider is asked for the lines that wait at most this often
    private static let saidCarry: Double = 60             // 4.0.0: a search the screen knew of goes on being said by the engine that starts on other lines within this (that engine needs some half a minute to its own search: its first pass, the failover, two looks)

    init(queue: DispatchQueue, store: SkyRayStore, log: RingLog, lines: [Line], policy: AutoPolicy, apiPort: Int, current: String,
         network: String, hint: Hint?, pacing: FetchPacing, traffic: @escaping () -> (up: Int64, down: Int64),
         payload: @escaping () -> (up: Int64, down: Int64, answered: Int64), onSwitch: @escaping (Line, String) -> Void) {
        self.queue = queue; self.store = store; self.log = log; self.lines = lines; self.policy = policy; self.apiPort = apiPort
        var armed = policy; armed.alarmOn = 1
        self.stallRule = armed
        self.pacing = pacing
        self.current = current; self.traffic = traffic; self.payload = payload; self.onSwitch = onSwitch
        self.network = network; self.hint = hint
        self.health = store.lineHealth(on: network)
        self.lastTrafficAt = AutoEngine.mono()
        var map: [String: String] = [:]
        for l in lines where map[l.label] == nil { map[l.label] = l.id }
        self.idOf = map
    }

    static func mono() -> Double { ProcessInfo.processInfo.systemUptime }
    private static func wall() -> TimeInterval { Date().timeIntervalSince1970 }

    /// The clocks and the sleeps as they stand, taken where a measurement or a pull begins (3.1.2, SleepWatch).
    private func watch() -> SleepWatch { SleepWatch(wall: AutoEngine.wall(), mono: AutoEngine.mono(), sleeps: sleeps) }
    /// Has the phone slept since `began`? Then what was measured meanwhile was frozen with it and says nothing of a line.
    private func slept(since began: SleepWatch) -> Bool {
        began.slept(wall: AutoEngine.wall(), mono: AutoEngine.mono(), sleeps: sleeps, asleepNow: paused)
    }
    /// For the log: how many seconds the clocks ran apart since `began` — the sleep's length (0 when it was only announced).
    private func apart(_ began: SleepWatch) -> Int { Int(began.ahead(wall: AutoEngine.wall(), mono: AutoEngine.mono())) }

    // MARK: the provider's calls

    func start() {
        let labels = lines.map { $0.label }
        // the start line: the best this network is known to have when the provider's choice is unknown here or held as
        // failed, else the hint's first, else the provider's choice
        let mine = label(current)
        if health.lastMs(mine) == nil || health.isDead(mine) {
            let known = health.bestKnown(labels)
            let best = known ?? hint?.arrange(labels).first { !health.isDead($0) && !(hint?.dead.contains($0) ?? false) }
            if let b = best, let id = idOf[b], id != current {
                switchTo(id: id, reason: known != nil ? "known best on \(network)" : "the box's advice")
            }
        }
        // 3.1.0: the engine before this one was searching (markSearching left the lines it held) and a fetch has brought others: the
        // old lines have just failed whatever the memory says of them, so new connections take the first new line now — the best of
        // them by the box's advice — and the new lines are measured before anything else (measureNew)
        if let mark = store.tunnelState.searchMark {
            store.updateTunnelState { $0.searchMark = nil }
            let fresh = SearchFetch.newSince(mark: mark, now: labels, at: Int64(AutoEngine.wall()))
            if !fresh.isEmpty {
                startNew = fresh.compactMap { idOf[$0] }.compactMap { line($0) }
                if let first = (hint?.arrange(fresh) ?? fresh).first, let id = idOf[first], id != current {
                    switchTo(id: id, reason: "a line the box just gave")
                }
            }
        }
        startedAt = AutoEngine.mono(); lastPassWall = Date()
        calmSince = Int64(AutoEngine.wall())                    // 4.0.2: the report's `k` counts from here
        stallQuietUntil = startedAt + AutoEngine.stallAfterSwitch   // 3.1.1: a tunnel's first seconds are no measure — every app dials at once, and nothing has answered yet
        schedule.start(now: startedAt, order: order(), delay: AutoEngine.startDelay)   // the first probe two seconds on, when the tunnel has settled (2.1.1)
        log.info("auto: \(lines.count) lines behind the balancer, on \(name(current)); network \(network), \(health.entries.count) lines remembered\(hint.map { ", the box advises \($0.order.count) (\($0.dead.count) dead\($0.outage ? ", outage" : ""))" } ?? ""); a pass every \(policy.roundSec) s, the first at \(policy.firstPaceSec) s a step")
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + AutoEngine.tick, repeating: AutoEngine.tick, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.tickNow() }
        t.resume()
        timer = t
    }

    func stop() {
        if searching {
            markSearching(true, force: true)                    // fresh at the moment it matters: the engine that starts next reads which lines are new
            pacing.search.ended(now: AutoEngine.mono())         // …and goes on with this search's pace (SearchFetch.resumeWithin)
            if searchSaid { pacing.saidLeftAt = AutoEngine.mono() }   // 4.0.0: …and, where the screen knows of this search, goes on saying it
        }
        stopped = true
        if timerSuspended { timer?.resume(); timerSuspended = false }   // a suspended source must not be cancelled
        timer?.cancel(); timer = nil
        store.saveLineHealth(health, on: network)
    }

    /// The device sleeps: the clock stops with it (no 1 Hz wake-ups); traffic cannot flow meanwhile either.
    func pause() {
        paused = true
        sleeps += 1                                             // 3.1.2: whatever is out now is measured across a sleep, and says nothing (SleepWatch)
        if !timerSuspended, let t = timer { t.suspend(); timerSuspended = true }
    }

    func resume() {
        paused = false
        samples.removeAll(); rateSamples.removeAll(); stallSamples.removeAll(); stallFloor = nil
        stallQuietUntil = max(stallQuietUntil, AutoEngine.mono() + AutoEngine.stallAfterSwitch)   // 3.1.1: the first seconds awake are no measure — everything dials at once
        recentCurrent.removeAll()                              // the clock stood still while the phone slept: nothing of before is recent (2.1.3)
        quietSince = AutoEngine.mono()                         // 4.0.0: the watching begins again: no reload for other lines in a wake's first half minute
        // 4.0.0: a verdict held from before the sleep is KEPT — its second look is what says how things are now, and it comes
        // secondLook after this wake (the radio wakes with the phone). Dropping it here sent a phone that sleeps and wakes in
        // short stretches back to the first probe at every wake: some eighteen seconds unbroken to a search where 3.1.2 needed
        // nine, and a phone in a pocket on dead lines might never have called the box (the independent review's finding)
        // …once a verdict: a phone awake for five seconds at a time would otherwise put the look off at every wake (the last
        // review's finding) — after the first such wake the look is taken at the first tick
        if silentAt != 0, !silentRearmed { silentAt = AutoEngine.mono(); silentRearmed = true }
        if timerSuspended, let t = timer { t.resume(); timerSuspended = false }
        // the phone woke (2.1.1): the line in use is probed now, and the whole picture again when it is old — nothing ran meanwhile
        guard schedule.nextProbeAt != nil else { return }
        let now = AutoEngine.mono()
        let age = Date().timeIntervalSince(lastPassWall)
        if !searching, age > AutoEngine.stalePass {
            schedule.freshen(now: now, order: order()); probesThisPass = 0
            log.info("auto: the phone woke with a picture \(Int(age / 60)) min old; the quick pass runs again")
        } else {
            schedule.wake(now: now)
        }
        // (4.0.0's first form made everything a wake had made due wait three seconds for the radio. Taken out again on the
        // independent review's finding: it re-armed a search's steps and the trickle at every wake too, so a phone awake for a
        // few seconds at a time took no step at all, where 3.1.2 took one within a second. What a wake's first probe may get
        // wrong is met by the second look instead: nothing is a search until every line has been silent twice, seconds apart.)
    }

    /// The app asked for the status: its chip is on screen, the line in use is kept fresh for it.
    func noteWatched() { watchedAt = AutoEngine.mono() }

    /// 4.0.0: other lines have come from the box — the app's fetch, the tunnel's own, one nobody told the tunnel of — and the
    /// tunnel still runs on the ones it started with. Until 3.1.2 it reloaded on them at once, in the middle of whatever the
    /// customer was doing. They wait: the set held goes on working, and the tick asks for the reload at a quiet moment
    /// (AutoCalm.applyNow) — or, in a search, when the link has answered and no line of the set held does (the provider and the
    /// app both follow this call with onFetched, which asks for that look: confirm).
    func linesWait() {
        guard !stopped, !linesPending else { return }
        linesPending = true
        log.info("auto: the box sent other lines; the tunnel takes them at a quiet moment")
    }

    /// 4.0.0: nothing waits any more — the set stored is the one the tunnel holds again, or there is none to take.
    func linesSettled() { linesPending = false }

    /// 4.0.0: the moment for the lines that wait. The provider reloads on them and this engine is replaced (its stop() leaves the
    /// search's mark and pace when it is searching: the engine that starts measures the new lines first). The provider cannot
    /// while a fetch of its own is out: then the lines go on waiting, and it is asked again takeAskGap later.
    private func takeLines(_ why: String) {
        guard linesPending, !stopped, let take = onTakeLines else { return }
        takeAskedAt = AutoEngine.mono()
        log.info("auto: the tunnel is to reload on the lines the box sent (\(why))")
        take()
    }

    /// For how long nothing has answered in THIS search — not since the first of a run of searches — by the WALL clock: this
    /// engine's own stands still while the phone sleeps, and a phone that has searched in a pocket for half an hour has searched
    /// for half an hour (the independent review's finding: counted in awake seconds, lines that waited for such a phone reached it
    /// only after thirty seconds of being awake — 3.1.2 took them at the wake).
    private func searchingFor(_ now: Double) -> Double { searching ? max(0, AutoEngine.wall() - searchEnteredWall) : 0 }

    /// 4.0.0: the screen is told of the search (TunnelState.searchSaid) — it has lasted, or the link has answered and no line did.
    /// The chip, which kept its last number meanwhile, follows.
    private func saySearch() {
        guard searching, !searchSaid else { return }
        searchSaid = true
        store.updateTunnelState { $0.searchSaid = true }
        tellLatency()
    }

    /// Wi-Fi ↔ mobile (or the path back after a gap): what was measured no longer holds. Another network's memory takes
    /// over intact — a line it holds as failed is left for its known-good one at once —; the same network coming back
    /// forgives every line. The first pass restarts in 15 s; a second event within a minute is the same.
    func onNetworkChanged(signature: String) {
        if signature != network {
            store.saveLineHealth(health, on: network)
            network = signature
            askedAgain = nil                              // 4.0.2: a run of failures on the old network says nothing here
            connectPullDue = true                         // the first impression on the new network (2.1.2)
            health = store.lineHealth(on: network)
            let labels = lines.map { $0.label }
            if health.isDead(label(current)), let best = health.bestKnown(labels), let id = idOf[best], id != current {
                switchTo(id: id, reason: "known good on \(network), \(name(current)) is not")
            }
        } else {
            health.forgive()
        }
        samples.removeAll(); rateSamples.removeAll(); stallSamples.removeAll(); stallFloor = nil
        stallQuietUntil = max(stallQuietUntil, AutoEngine.mono() + AutoEngine.stallAfterSwitch)   // 3.1.1: …and what the apps send in a network's first seconds is no measure
        recentCurrent.removeAll()                              // the chip's recent readings were the old network's (2.1.3)
        decision.firstSwitchDone = false
        let now = AutoEngine.mono()
        let before = schedule.lastNetworkAt
        schedule.networkChanged(now: now, settle: AutoEngine.networkSettle)
        if schedule.lastNetworkAt != before {
            // 4.0.0: a verdict held on the old network is not looked at again on this one — the first pass runs. Only here: an event
            // the schedule takes for the same one (a second within a minute) starts no pass, and a held verdict wiped by it would
            // have left a dead set unlooked-at until the trickle came round (the second review's finding, on Android)
            silentAt = 0
            schedule.order = order()
            probesThisPass = 0
            log.info("auto: the network changed (\(network)); the first pass runs again from \(Int(AutoEngine.networkSettle)) s on")
        } else if silentAt != 0 {
            // the event starts no pass (the schedule takes it for the one of a moment ago), so the held verdict is kept — and its
            // second look waits for this network to settle, like everything else (the last review's finding, on Android)
            silentAt = now + AutoEngine.networkSettle - AutoCalm.secondLook
            silentRearmed = true
        }
    }

    /// The customer pressed Test latency: every line measured now, the decision made by the margin alone, the outcome
    /// said — "switched", "kept" or "none" (no line answers) — on the queue; the trickle re-seeded best-first after it.
    /// "void" (3.1.2): the phone slept under the test — nothing was measured, and the app says nothing.
    func pingAll(completion: @escaping (String) -> Void) {
        if stopped { completion("none"); return }
        if measuring {
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { completion("none"); return }   // the engine was replaced meanwhile (a reload): the app still gets its answer
                self.pingAll(completion: completion)
            }
            return
        }
        measuring = true
        let timeout = policy.probeTimeoutSec * 1000
        // every line in one batch, the line in use among them (2.1.3): until 2.1.2 the line in use went first and alone, and a probe
        // alone on an idle link pays the radio's wake-up — it read 300 ms where the lines read together read 160, so every test
        // moved off it and the next test moved back
        measureSet(lines, concurrency: max(1, lines.count), timeoutMs: timeout, whole: true) { [weak self] out in
            guard let self = self else { completion("none"); return }
            guard out != nil else {                             // 3.1.2: the phone slept under the test — nothing is decided, reported or re-seeded
                self.measuring = false
                completion("void")
                return
            }
            do {
            self.measuring = false
            let moved = self.decide(.manual, reason: "manual")
            self.report(trigger: "manual", switched: moved)
            self.updateSearching()
            if !self.searching { self.schedule.reseed(now: AutoEngine.mono(), order: self.order(), policy: self.policy, draw: Double.random(in: 0..<1)) }
            self.movedInPass = false
            self.probesThisPass = 0
            self.store.saveLineHealth(self.health, on: self.network)
            let answered = self.lines.contains { (self.results[$0.id] ?? 0) > 0 }
            completion(!answered ? "none" : (moved ? "switched" : "kept"))
            }
        }
    }

    // MARK: the loop

    private func tickNow() {
        guard !paused, !stopped, !expired else { return }   // expired: nothing to look for until the link answers again (2.1.2)
        let now = AutoEngine.mono()
        sample(now)
        let watched = now - watchedAt < AutoEngine.watchedFor
        if searching {
            markSearching(true)                                 // every markEvery: whichever fetch brings other lines, the engine after this one knows which are new
            // 4.0.0: a search that has lasted is said on the screen now (most are the phone's own network for a few seconds)
            // (in awake seconds: a search that slept in a pocket is not flashed on the screen at the moment the phone is picked up,
            // before a single line has been asked again — the last review's finding)
            if !searchSaid, AutoCalm.shown(searchingFor: max(0, now - searchEnteredAt), confirmed: pacing.search.confirmed) { saySearch() }
            // a search's calls (3.1.0), whether a measurement is out or not: paced by their outcome; after the first ten minutes only
            // while the app is on screen (then the app makes them) or once in SearchFetch.idleEvery — a phone with no way out at all
            // does not dial every minute for hours. Traffic is not asked: the fetch's own lookups may count as traffic here.
            if !fetchOut, pacing.search.due(now: now), pacing.search.allowed(now: now, warm: false, watched: watched, lastStart: pacing.lastSearchFetchAt) { askFetch("search", now: now) }
        }
        guard !measuring else { return }
        if !startNew.isEmpty, now - startedAt >= AutoEngine.startDelay { measureNew(); return }
        if confirmDue {
            confirmDue = false
            if searching {
                // the link has just answered. Not told yet: the lines once more, then the box is told. Told already: the steps go on
                // looking — unless they are held (past ten minutes with the phone put away): then this call's answer is the moment to
                // look, so that a phone nobody touches finds its lines again by itself and not only when it is picked up
                let inUse = now - lastTrafficAt < Double(policy.warmSec) || watched
                let held = !inUse && (schedule.searchingSince.map { now - $0 > AutoSchedule.searchGateAfter } ?? false)
                // 3.1.2: an answer of the link from before a sleep says nothing of the phone's network now. A look for lines that
                // came back is good at any moment; telling the box that every line failed is not — on such an answer the lines are
                // looked at and nothing is told (confirm's lookOnly), and the telling waits for the link's next answer
                let stale = confirmSince.map { slept(since: $0) } ?? false
                if !pacing.search.confirmed {
                    if stale { log.info("auto: the link's answer is from before a sleep: the lines are looked at, and the box is told nothing on its word") }
                    confirm(lookOnly: stale)
                    return
                }
                // 4.0.0: …and with other lines waiting, the look decides whether they are taken now (confirmed)
                if held || linesPending { confirm(lookOnly: stale); return }
            }
        }
        // 4.0.0: other lines wait until nothing would be held up by taking them — no byte for half a minute by the engine's own
        // watching with SkyRay not on screen (what stands for "the screen is off" here: see the header), five minutes with it on
        // screen — or a search that has gone on
        if linesPending, now - takeAskedAt >= AutoEngine.takeAskGap,
           AutoCalm.applyNow(searchingFor: searching ? searchingFor(now) : nil, quietFor: now - quietSince, screenOff: !watched, confirmedNone: false) {
            takeLines(searching ? "no line has answered for \(Int(searchingFor(now))) s" : "nothing has moved for \(Int(now - quietSince)) s\(watched ? ", SkyRay on screen" : "")")
            return
        }
        // the box's way back, `calm` without 4: nothing waits — the tunnel reloads on other lines at once, as until 3.1.2 (the
        // stored policy is read every takeAskGap while lines wait, not every second)
        if linesPending, now - takeAskedAt >= AutoEngine.takeAskGap, now - waitAskedAt >= AutoEngine.takeAskGap {
            waitAskedAt = now
            if !livePolicy().linesWait { takeLines("the box says nothing is to wait"); return }
        }
        // 4.0.0 — nothing answers is looked at twice: the second look
        if silentAt != 0 {
            if searching {
                silentAt = 0                                    // a search began by another road (the memory's): nothing is held
            } else if now - silentAt >= AutoCalm.secondLook {
                if let cur = line(current) { sweep(cur: cur, tried: [], reason: silentReason, second: true); return }
                silentAt = 0
            } else {
                // the verdict is held, and so is the tick: nothing else is measured or decided until the second look. (The second
                // review's finding, on Android: the pass went on meanwhile — its step, then a decision on a number left from another
                // network and a pull on a dead line — and the search began some sixteen seconds after the first sweep, not six.)
                return
            }
        }
        // the stall detector: judged at the newest sample's own time
        if !searching, now >= stallQuietUntil, let judgedAt = stallSamples.last?.at, stallRule.stalled(stallSamples, now: judgedAt) {
            // …and once more by the policy the last fetch brought, so that the box's word reaches a tunnel that stays up: without
            // `alarm` 1 (the default is off since 4.0.0) the detector rests a minute (the stored policy is not read every second), a
            // longer `stall` is simply waited out
            let live = AutoPolicy.parse(store.loadSnapshot()?.info.autoPolicy)
            if live.alarmOn <= 0 {
                stallQuietUntil = now + AutoEngine.stallFalseAlarmRest
            } else if live.stalled(stallSamples, now: judgedAt) {
                forgiveStall()                     // what waited has been taken note of: whatever is found now, it is not judged again
                stallQuietUntil = now + AutoEngine.stallProbeGap
                log.warn("auto: bytes out and none back on \(name(current)) (they have waited \(live.stallSec) s and the time to send them)")
                failover(reason: "stall")
                return
            }
        }
        let warm = now - lastTrafficAt < Double(policy.warmSec)
        let inUse = now - lastTrafficAt < Double(policy.idleSec)
        if inUse, !wasInUse { schedule.wake(now: now); log.info("auto: traffic is back after the idle gap; the line in use is probed") }
        wasInUse = inUse
        let wall = AutoEngine.wall()
        let due: (String) -> Bool = { id in self.health.due(self.label(id), now: wall) }
        let action = schedule.action(now: now, warm: warm, watched: watched, searching: searching, current: current, due: due)
        switch action {
        case .probe(let ids)?:
            searching ? searchStep(ids) : probeLines(ids)
        case .probeCurrent?:
            probeCurrentLine()
        case nil:
            // a step whose time has come with nothing left to probe before the rotation's end: the pass ends here
            if !searching, let n = schedule.nextProbeAt, now >= n, warm || watched || schedule.forced || schedule.phase == .first {
                let first = schedule.phase == .first
                if probesThisPass > 0 { passEnded(first: first) }
                schedule.nothingDue(now: now, policy: policy, draw: Double.random(in: 0..<1), active: activeCount(due))
            }
        }
    }

    /// What waits is forgiven (3.1.1): everything the apps have sent so far counts as answered, in the samples that are kept and in
    /// every reading to come. The samples themselves stay — what was handed over lately may still sit in the phone's buffers, and
    /// the rule reckons with that. Called where the engine has judged the line or taken another: the same bytes are not judged twice.
    private func forgiveStall() {
        // a fresh reading: what was handed over since the last tick is forgiven too — and before any tick (start() itself takes
        // another line) the mark is the tunnel's counter as it stands, not nothing
        let up = payload().up
        if up < lastTcpUp { stallFloor = nil; stallSamples.removeAll(); return }    // the tunnel's counters begun again: the next reading is the mark
        stallFloor = up; lastTcpUp = up
        stallSamples = stallSamples.map { $0.forgiven }
    }

    /// How many lines the rotation can probe right now (the pace spreads the round over them).
    private func activeCount(_ due: (String) -> Bool) -> Int {
        lines.filter { due($0.id) && ($0.id != current || schedule.phase != .first) }.count
    }

    /// The counters every tick: traffic (the idle and warm clocks, the stall detector) and the download rate window.
    private func sample(_ now: Double) {
        let t = traffic()
        // 4.0.0, the quiet clock: nothing was watched across a gap (the wall clock ran on while the engine did not — a sleep
        // nobody announced, a held queue, a subscription that had ended), and a byte either way begins it again
        let wallNow = AutoEngine.wall()
        if wallNow - lastWatchWall > AutoEngine.sampleGap { quietSince = now }
        lastWatchWall = wallNow
        if let last = samples.last, t.up != last.up || t.down != last.down { lastTrafficAt = now; quietSince = now }
        samples.append(AutoPolicy.Sample(at: Date(), up: t.up, down: t.down))
        if samples.count > AutoEngine.samplesKept { samples.removeFirst(samples.count - AutoEngine.samplesKept) }
        // the stall detector's samples: the sessions' TCP payload, on the engine's own clock. Counters begun again (another tunnel
        // under this engine) or a tick that came late: nothing is read across it
        let p = payload()
        if let last = stallSamples.last, p.up < last.up || p.down < last.down || now - last.at > AutoEngine.sampleGap {
            // counters begun again, or a long gap: what waited before is not this moment's to judge. A tick merely held for a few
            // seconds keeps the tunnel's mark: what waited then still waits
            if p.up < last.up || p.down < last.down || now - last.at > AutoEngine.stallForgetGap { stallFloor = nil }
            stallSamples.removeAll()
        }
        if stallFloor == nil || p.up < (stallFloor ?? 0) { stallFloor = p.up }    // a start, a gap, a new tunnel: what waited before is not this engine's to judge
        lastTcpUp = p.up
        stallSamples.append(AutoPolicy.StallSample(at: now, up: p.up, down: p.down, answered: max(p.answered, stallFloor ?? 0)))
        if stallSamples.count > AutoPolicy.stallSamples { stallSamples.removeFirst(stallSamples.count - AutoPolicy.stallSamples) }
        rateSamples.append((at: now, down: t.down))
        rateSamples.removeAll { now - $0.at > AutoEngine.rateWindow + AutoEngine.tick }
        if let base = rateSamples.first(where: { now - $0.at >= AutoEngine.rateWindow }) ?? rateSamples.first, now - base.at >= AutoEngine.rateWindow - 0.5 {
            let bytes = t.down - base.down
            if bytes >= AutoEngine.rateMinBytes {
                let kbps = Int64(Double(bytes) * 8 / (now - base.at) / 1000)
                passRateKbps = max(passRateKbps, kbps)
            }
        }
    }

    // MARK: the trickle

    /// The lines in the order the trickle takes them: what this network's memory knows good, by time; then the lines it
    /// has not seen, in the box's advised order where there is one (its dead ones last among them), else the
    /// subscription's; then the lines the memory holds as failed. By id.
    private func order() -> [String] {
        let labels = lines.map { $0.label }
        let good = health.bestFirst(labels).filter { health.lastMs($0) != nil && !health.isDead($0) }
        let unseen = labels.filter { health.lastMs($0) == nil && !health.isDead($0) }
        let dead = labels.filter { health.isDead($0) }
        return (good + (hint?.arrange(unseen) ?? unseen) + dead).compactMap { idOf[$0] }
    }

    private func label(_ id: String) -> String { lines.first { $0.id == id }?.label ?? id }
    private func name(_ id: String) -> String { lines.first { $0.id == id }?.remark ?? id }
    private func line(_ id: String) -> Line? { lines.first { $0.id == id } }
    private func resultOf(label: String) -> Int64 { idOf[label].flatMap { results[$0] } ?? 0 }

    /// One step of the trickle (one line; two in the first pass): measured, recorded; the first pass may correct the
    /// start once; a wrapped rotation is a pass — the steady decision and the report. The line in use failing its
    /// full-window probe here is a failover — once it has been asked again (4.0.2, askAgain), and before the pass's end can
    /// take it for a line to leave (stepDone).
    private func probeLines(_ ids: [String]) {
        let which = ids.compactMap { line($0) }
        guard !which.isEmpty else { return }
        let first = schedule.phase == .first
        let scout = schedule.fallback && schedule.cursor == 0   // the first probe of a pass on the fallback tries the target
        let url = schedule.fallback && !scout ? Etha.probeFallbackURL : Etha.probeURL
        let timeout = (first ? min(policy.probeTimeoutSec, AutoEngine.firstPassTimeoutSec) : policy.probeTimeoutSec) * 1000
        measuring = true
        let back0 = payload().down
        measureOnce(which, concurrency: which.count, url: url, timeoutMs: timeout) { [weak self] out in
            guard let self = self else { return }
            guard let out = out else { self.measuring = false; return }   // no measurement (3.1.2: the phone slept under it): the step stays due
            let backBytes = self.backSince(back0)               // 4.0.2: what the tunnel handed back to the phone's apps while this was measured
            if scout {
                let back = out.values.contains { $0 > 0 }
                self.schedule.fallback = AutoSchedule.nextFallback(current: true, targetAnswered: back, fallbackAnswered: false)
                if back { self.log.info("auto: the probe target answers again; measuring against it") }
            }
            // 4.0.2 — the line in use found no answer in its full window: asked again first, before the failure is recorded, shown on
            // the chip, reported or decided on. Not in the first pass (its window is the short one, and its one correction of the
            // start is its own rule), and not in the scout's step (that probe asks a target known to be down: it says nothing of
            // the line, and the question — which goes to the fallback — would count an answer that was never in doubt).
            let inUse = self.current
            if !first, !scout, (out[inUse] ?? 0) < 0, self.asksAgain(inUse, backBytes: backBytes), let cur = self.line(inUse) {
                self.askAgain(cur, backBytes: backBytes) { [weak self] ms in
                    var read = out
                    if let ms = ms { read[inUse] = ms }
                    self?.stepDone(which, out: read, first: first)
                }
                return
            }
            self.stepDone(which, out: out, first: first)
        }
    }

    /// The step's end: recorded; the first pass's one correction; the pass's end when the rotation wrapped; and the line in use
    /// still without an answer is the failover's — its race, its proof, the judgment of the line left, its own report and fetch.
    /// 4.0.2: …also when this step ends the pass. Until 4.0.0 the pass's end came first, and its steady decision — which leaves
    /// a failed line in use at once for the best line by its last reading (AutoDecision.target) — moved new connections on the
    /// one failed test: no race, no judgment, the line held as failed and reported so. That was every failed test of a line in
    /// use that happened to be the pass's last — seldom, by the look of it: a round takes the lines known good first, and of the
    /// 733 round-end reports that reached the box in the four days before this was written none showed such a move (a sample:
    /// a round's report reaches the box only when a fetch comes before the next round's).
    private func stepDone(_ which: [Line], out: [String: Int64], first: Bool) {
        record(out, which: which)
        probesThisPass += which.count
        let now = AutoEngine.mono()
        let wall = AutoEngine.wall()
        let due: (String) -> Bool = { id in self.health.due(self.label(id), now: wall) }
        let passEnd = schedule.probed(now: now, ids: which.map { $0.id }, policy: policy, draw: Double.random(in: 0..<1), active: activeCount(due))
        measuring = false
        if first, decide(.first, reason: "first pass") { movedInPass = true }
        let failed = (out[current] ?? 0) < 0                    // the line in use was probed in this step and found no answer
        if passEnd { passEnded(first: first, steady: !failed) }
        // the line in use not answering is a failover — and so is its answer within a minute of a pull that carried nothing
        // (3.1.2): the failover that pull began may have been slept under, and this probe is what stands in for it. Read after
        // the pass's end, as it always was: where the pass's end moved new connections, it is the line just taken that is asked
        if which.contains(where: { $0.id == current }), !answers(out, current) {
            let how = (out[current] ?? -1) < 0 ? "did not answer its probe" : "answers, and carried nothing a moment ago"
            log.warn("auto: \(name(current)) \(how)")
            failover(reason: "probe")
            return
        }
        updateSearching()
    }

    /// A pass is over, by its last probe or by a tail of lines waiting their retry: the steady decision, the report, the
    /// rate window, the memory saved. `steady` false (4.0.2): no steady decision this time — the line in use has just failed
    /// the pass's last step, and the failover that follows is what decides.
    private func passEnded(first: Bool, steady: Bool = true) {
        if !first, steady, decide(.passEnd, reason: "pass end") { movedInPass = true }
        report(trigger: first ? "first" : "auto", switched: movedInPass)
        movedInPass = false
        passRateKbps = 0
        probesThisPass = 0
        lastPassWall = Date()
        store.saveLineHealth(health, on: network)
        if first { connectPull() }
    }

    /// The line in use's own probe (every currentSec while the app is on screen, and once when traffic returns): its
    /// number to the chip; a full-window failure, the failover — once it has been asked again (4.0.2, askAgain).
    private func probeCurrentLine() {
        guard let l = line(current) else { return }
        measuring = true
        let back0 = payload().down
        measureOnce([l], concurrency: 1, url: schedule.fallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: policy.probeTimeoutSec * 1000) { [weak self] out in
            guard let self = self else { return }
            guard let out = out else { self.measuring = false; return }   // no measurement (3.1.2: the phone slept under it): the probe stays due
            let backBytes = self.backSince(back0)               // 4.0.2: what the tunnel handed back to the phone's apps while this was measured
            if (out[l.id] ?? -1) < 0, !self.firstReading, !self.earlyRetried, AutoEngine.mono() - self.startedAt < AutoEngine.earlyRetryWindow {
                // the first probe after Connect ran on a tunnel still settling: once more in a second, nothing held against the line (2.1.1)
                self.earlyRetried = true
                self.schedule.currentDueAt = AutoEngine.mono() + AutoEngine.earlyRetry
                self.measuring = false
                self.log.info("auto: \(l.remark) gave no answer right after Connect; once more in a second")
                return
            }
            // 4.0.2: no answer in the full window — asked again first, before the failure is recorded or shown. Not while the
            // first pass runs (after Connect, a network change, a wake on an old picture): a start on a dead line is to be left
            // as fast as it always was
            if (out[l.id] ?? 0) < 0, l.id == self.current, self.schedule.phase != .first, self.asksAgain(l.id, backBytes: backBytes) {
                self.askAgain(l, backBytes: backBytes) { [weak self] ms in
                    var read = out
                    if let ms = ms { read[l.id] = ms }
                    self?.currentProbed(l, out: read)
                }
                return
            }
            self.currentProbed(l, out: out)
        }
    }

    private func currentProbed(_ l: Line, out: [String: Int64]) {
        record(out, which: [l])
        schedule.currentProbed(now: AutoEngine.mono(), policy: policy)
        measuring = false
        // no answer — or one within a minute of a pull that carried nothing (3.1.2, as in the trickle). (4.0.2: nothing when new
        // connections moved under the probe — another network —: that line is no longer the one in use)
        guard l.id == current, !answers(out, l.id) else { return }
        let how = (out[l.id] ?? -1) < 0 ? "did not answer its probe" : "answers, and carried nothing a moment ago"
        log.warn("auto: \(l.remark) \(how)")
        failover(reason: "probe")
    }

    /// How much the tunnel has handed back to the phone's apps since `before` (a reading of the sessions' TCP payload,
    /// `payload().down` — the same reading as Android's; the engine's own requests do not pass it). Everything the tunnel carries is in it: also what the
    /// routing sends past the lines (Iranian sites and addresses, the local network), and what still comes on connections
    /// opened on a line left earlier or before a reload. -1 when the counters began again meanwhile (4.0.2).
    private func backSince(_ before: Int64) -> Int64 {
        let now = payload().down
        return now >= before ? now - before : -1
    }

    /// 4.0.2 — is a failed test of the line in use (`id`) to be asked again? It found no answer in its full window while the
    /// tunnel handed the phone's apps `backBytes` in that same window. Yes when that is enough (AutoCalm.carried) — unless
    /// the box says no (`calm` without 8), its pull failed a moment ago (an answer would count for nothing), or it has had its
    /// question in this run of failures and has not answered since (`askedAgain`: one second question, not one for every test).
    /// The callers leave it out while the first pass runs and in the scout's step.
    ///
    /// What the bytes are and are not: everything the tunnel handed back (backSince) — not only what came through this line.
    /// So a line that is really dead is asked again too, while Iranian sites or old connections on another line still feed
    /// the phone, and is left one window later than it used to be. That is the rule's price, and the reason the bytes buy a
    /// question and never a verdict.
    private func asksAgain(_ id: String, backBytes: Int64) -> Bool {
        AutoCalm.carried(backBytes: backBytes) && askedAgain != id && !pullFailedNow(id) && livePolicy().askAgain
    }

    /// …the question: the line alone, the full window, BEFORE the failure is recorded, shown, reported or decided on.
    /// `completion(ms)`: its answer when it answered — the step then reads as if the first test had; nil when it stayed
    /// silent — the first test stands, and everything goes on as it did until 4.0.0. NO completion at all when the phone
    /// slept under the question, or when it was overtaken (the engine stopped; new connections moved to another line; the
    /// network changed under it): the whole step is void, as a measurement slept under always was — nothing is recorded and nothing
    /// follows; awake again the line in use is probed first (measureOnce has asked for that), and that probe decides, with
    /// no second question (`askedAgain` stays), so that no wake has to be longer than it had to be before. (The first form
    /// of this rule asked AFTER the failure was recorded: the chip went red for the length of the question, and a pass that
    /// ended on that step moved before it was asked. The second form let a question slept under go on to the failover's
    /// race at the wake, on a failure from before the sleep: until 4.0.0 a failover slept under was dropped.)
    private func askAgain(_ cur: Line, backBytes: Int64, completion: @escaping (Int64?) -> Void) {
        askedAgain = cur.id
        log.info("auto: \(cur.remark) gave no answer while \(backBytes / 1024) kB came back through the tunnel: asked once more before anything is built on it")
        measuring = true
        let netAt = schedule.lastNetworkAt                      // a network event under the question voids it (below)
        measureOnce([cur], concurrency: 1, url: schedule.fallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: policy.probeTimeoutSec * 1000) { [weak self] again in
            guard let self = self else { return }
            self.measuring = false
            // void: slept under, stopped, or overtaken — new connections on another line, or the network changed under the question
            // (the line may be the same: what was measured belongs to the network that is gone, and its pass was begun again)
            guard !self.stopped, let again = again, cur.id == self.current, self.schedule.lastNetworkAt == netAt else { return }
            self.calmK[0] += 1                                   // counted when it was really asked: a void question is none
            guard let ms = again[cur.id], ms > 0 else {
                self.log.warn("auto: \(cur.remark) is silent a second time")
                completion(nil)
                return
            }
            self.calmK[1] += 1
            self.stay(cur, reason: "asked again", within: Int(ms))   // a verdict held a moment ago is answered with it, and the alarm rests a minute — as after the race this line would have won
            completion(ms)
        }
    }

    /// The failover (3.1.0): the line in use and up to three backups in other ranges probed together within failoverMs. The
    /// line in use answering: nothing moves, the alarm rests a minute — after a stall it is pulled first (a line the network
    /// has soft-killed answers a HEAD and carries nothing). It failing and a backup answering: new connections move at once
    /// to the fastest that answered; the line taken is pulled, and left for the next that answered when it carries nothing;
    /// and only then is the line left judged — asked once more with the full window, and held as failed when it is silent
    /// again (4.0.0, judge: until 3.1.2 it was held as failed at the move, on the short window's word, and five in six of
    /// the lines left so answered again within the hour). No backup answering: every line at once (sweep). The short window
    /// itself condemns nobody — answers are kept, failures not. `currentFailed`: the line in use is already known to have
    /// failed (a probe, or a pull): not probed again here. `pullFailedToo`: it was a pull that failed — the line answers and
    /// carries nothing, so an answer of it counts for nothing for a minute.
    private func failover(reason: String, currentFailed: Bool = false, pullFailedToo: Bool = false) {
        guard let cur = line(current), !measuring, !stopped else { return }
        if pullFailedToo { pullFailedAt[cur.id] = AutoEngine.mono() }
        let backups = backupsFor(cur)
        let which: [Line] = (currentFailed ? [] : [cur]) + backups
        if which.isEmpty { silent(cur); updateSearching(force: true); return }
        measuring = true
        measureOnce(which, concurrency: which.count, url: schedule.fallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: policy.failoverMs) { [weak self] out in
            guard let self = self else { return }
            self.measuring = false
            guard !self.stopped else { return }
            guard let out = out else { return }                 // no measurement (3.1.2: the phone slept under it): no failover is built on it — the probe after the wake stands in
            self.record(out, which: which, condemn: false)      // a 1.5-s window: answers count, failures do not
            let move: () -> Void = { [weak self] in self?.failoverMove(reason: reason, cur: cur, backups: backups, out: out) }
            if !currentFailed, self.answers(out, cur.id) {
                self.curStays(cur, reason: reason, within: self.policy.failoverMs) { stays in if !stays { move() } }
                return
            }
            // 4.0.0 — one answer is not a verdict. After a stall alarm the line in use was silent in the short window and fewer than
            // two backups were heard: that is the race it loses in every bad second of the phone's own radio (it must answer by
            // itself, "the backups" need only one of three). It is asked once more, alone, in the sweep's window, before anything
            // moves; silent again, new connections go to the backup that answered — three seconds later than they used to, in the
            // one case where they should
            let heard = backups.filter { self.answers(out, $0.id) }.count
            if reason == "stall", !currentFailed, !self.pullFailedNow(cur.id), heard > 0, !AutoCalm.othersClearlyAnswer(backups: backups.count, answered: heard) {
                let window = min(self.policy.probeTimeoutSec * 1000, AutoEngine.sweepTimeoutMs)
                self.measuring = true
                self.measureOnce([cur], concurrency: 1, url: self.schedule.fallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: window) { [weak self] again in
                    guard let self = self else { return }
                    self.measuring = false
                    guard !self.stopped else { return }
                    guard let again = again else { return }     // no measurement (3.1.2: the phone slept under it): no failover is built on it — the probe after the wake stands in
                    guard self.answers(again, cur.id) else { move(); return }
                    self.record(again, which: [cur], condemn: false)
                    self.curStays(cur, reason: reason, within: window) { stays in if !stays { move() } }
                }
                return
            }
            move()
        }
    }

    /// The line in use has answered its HEAD within `ms`. After a stall that is not the whole story — a line the network has
    /// soft-killed answers a HEAD and carries nothing (2.1.2): the pull is the second opinion. `completion(true)`: it stays, the
    /// alarm rests a minute (and a line that carries slowly may be left for a faster one). `completion(false)`: it answers and
    /// its bytes stopped — the stall is real, and the failover goes on. No word at all when the phone slept under the proof
    /// (3.1.2): no verdict on the stall, and no minute's rest for the alarm.
    private func curStays(_ cur: Line, reason: String, within ms: Int, completion: @escaping (Bool) -> Void) {
        guard reason == "stall" else { stay(cur, reason: reason, within: ms); completion(true); return }
        pull(cur, why: "s") { [weak self] got in
            guard let self = self else { return }
            if got.sleptUnder { return }
            if let p = got.pull, !p.carries {
                self.log.warn("auto: \(cur.remark) answers but carries nothing: the stall is real")
                self.pullFailedAt[cur.id] = AutoEngine.mono()
                completion(false)
                return
            }
            self.stay(cur, reason: reason, within: ms)
            if got.pull?.endLetter == "w" { self.slowEscape(reason: "slow under a stall") }   // it carries, slowly: a faster line may take over
            completion(true)
        }
    }

    private func stay(_ cur: Line, reason: String, within ms: Int) {
        silentAt = 0                                           // 4.0.0: the line in use answers: a verdict held a moment ago is answered with it
        stallQuietUntil = AutoEngine.mono() + AutoEngine.stallFalseAlarmRest
        log.info("auto: \(cur.remark) answers within \(ms) ms (\(reason)): staying")
    }

    /// A line whose pull failed — it answers and carries nothing — is not believed by its HEAD for pullFailedFor: not taken by a
    /// failover, a sweep or a search step, whatever it answers meanwhile.
    private func pullFailedNow(_ id: String) -> Bool {
        guard let at = pullFailedAt[id] else { return false }
        return AutoEngine.mono() - at < AutoEngine.pullFailedFor
    }

    /// Did the line answer in this measurement — and is its answer to be believed (pullFailedNow)?
    private func answers(_ out: [String: Int64], _ id: String) -> Bool { (out[id] ?? -1) > 0 && !pullFailedNow(id) }

    /// Up to three other lines for the failover: the ones this network's memory knows good (by time), then the ones it has not
    /// seen (in the box's advised order) — each in another range than the line in use and than each other where there are such
    /// (Backups) —, and only to make the count the ones held as failed or called dead by the box.
    private func backupsFor(_ cur: Line) -> [Line] {
        let others = order().filter { $0 != cur.id }.compactMap { line($0) }
        let out: (Line) -> Bool = { l in self.health.isDead(l.label) || (self.hint?.dead.contains(l.label) ?? false) }
        let asLine: (Line) -> Backups.Line = { Backups.Line(id: $0.id, server: $0.server, label: $0.label) }
        let ids = Backups.pick(current: asLine(cur), preferred: others.filter { !out($0) }.map(asLine), count: AutoEngine.backups, fill: others.filter(out).map(asLine))
        return ids.compactMap { line($0) }
    }

    /// The failover once the line in use is known not to answer (or not to carry): the fastest backup that answered and
    /// carries takes over; none: every line at once.
    private func failoverMove(reason: String, cur: Line, backups: [Line], out: [String: Int64]) {
        let answered = backups.filter { answers(out, $0.id) }.sorted { (out[$0.id] ?? Int64.max) < (out[$1.id] ?? Int64.max) }
        moveToFirstThatCarries(cur: cur, answered: answered, why: "failover after \(reason)", curAlive: false) { [weak self] moved in
            guard let self = self, !moved else { return }
            self.sweep(cur: cur, tried: backups, reason: reason)
        }
    }

    /// New connections move to the first of `answered` (lines that answered a moment ago, best first) that carries; a line whose
    /// pull failed within the last minute is passed over. `completion(true)` when a line was taken: the box is told (the report,
    /// one quiet fetch).
    ///
    /// `curAlive` false — the line in use has just missed its window: the move comes first (new connections are better off on a
    /// line that answers than on one that does not, for the second or three the pull takes), and the line taken is then pulled
    /// (2.1.2: a line that answers a HEAD may carry nothing); one that carries nothing is held as failed and the next takes over.
    /// When none carries, new connections go back to the line they came from, so that `current` is the line the caller knows.
    /// 4.0.0 — the line left is judged only now, when a line has answered and carried and the phone's own network is therefore
    /// known to work (judge): silent through the full window, it failed (held, "failover", the quiet fetch); answering, it was
    /// a moment (nothing held, "stall", no fetch). Its own bytes having stopped in a pull is proof enough without it.
    /// `curAlive` true — the line in use still answers: the proof first, then the move (as before 3.1.0); nothing is held against
    /// the line in use, and nothing moves unless a line is proved to carry (no pull to make — the hour's budget — means no move).
    /// `moved`: a line has been taken and left already in this walk.
    private func moveToFirstThatCarries(cur: Line, answered: [Line], why: String, curAlive: Bool, moved: Bool = false, completion: @escaping (Bool) -> Void) {
        var rest = answered.filter { $0.id != cur.id && !pullFailedNow($0.id) }
        guard !rest.isEmpty, !stopped else {
            if moved, current != cur.id { switchTo(id: cur.id, reason: "nothing that answered carries: back on the line it came from") }
            completion(false)
            return
        }
        let alt = rest.removeFirst()
        if curAlive {
            pull(alt, why: "w") { [weak self] got in
                guard let self = self else { return }
                guard let p = got.pull else { completion(false); return }   // no pull made, or slept under (3.1.2): nothing is proved, nothing moves
                if !p.carries {
                    self.condemn(alt.id); self.pullFailedAt[alt.id] = AutoEngine.mono()
                    self.moveToFirstThatCarries(cur: cur, answered: rest, why: why, curAlive: true, moved: moved, completion: completion)
                    return
                }
                guard self.switchTo(id: alt.id, reason: why) else {
                    self.moveToFirstThatCarries(cur: cur, answered: rest, why: why, curAlive: true, moved: moved, completion: completion)
                    return
                }
                self.failoverDone(failed: false)                 // the line left still answers: nothing is held against it
                completion(true)
            }
            return
        }
        guard switchTo(id: alt.id, reason: why) else {
            moveToFirstThatCarries(cur: cur, answered: rest, why: why, curAlive: false, moved: moved, completion: completion)
            return
        }
        pull(alt, why: "w") { [weak self] got in
            guard let self = self else { return }
            if got.pull?.carries == false {                     // it answers but carries nothing: not it, the next one (no pull made, or slept under: the move stands)
                self.log.warn("auto: \(alt.remark) answers but carries nothing: the next line that answered")
                self.condemn(alt.id); self.pullFailedAt[alt.id] = AutoEngine.mono()
                self.moveToFirstThatCarries(cur: cur, answered: rest, why: why, curAlive: false, moved: true, completion: completion)
                return
            }
            // 4.0.0 — leave fast, judge slow: a line has answered and carried, so the phone's own network works at this moment; the
            // line left is held as failed only when its own bytes stopped, or when it is silent through a full window now
            self.judge(cur, proofSlept: got.sleptUnder) { [weak self] failed in
                guard let self = self else { return }
                if failed { self.condemn(cur.id) }
                self.failoverDone(failed: failed)
                completion(true)
            }
        }
    }

    /// 4.0.0 — leave fast, judge slow. New connections have just left `line` on a short window's word, and the line taken has
    /// answered and carried: the phone's own network works at this moment. `line` is asked once more, alone, with the full
    /// window. `completion(true)`: it failed — silent through the full window while another line carries, or its own bytes had
    /// stopped in a pull (no second question then). `completion(false)`: it answers — a moment, not a failure; its answer is
    /// kept, and a failure its last probe left on it is gone. Nothing is held against it either where nothing can be known:
    /// the proof was slept under (`proofSlept`, 3.1.2), the phone sleeps, or it sleeps under this measurement.
    private func judge(_ line: Line, proofSlept: Bool, completion: @escaping (Bool) -> Void) {
        if pullFailedNow(line.id) { completion(true); return }
        // the box's way back, `calm` without 1: no second question — the line left is held as failed at the move, as until 3.1.2
        guard livePolicy().judgeSlow else { completion(true); return }
        guard !proofSlept, !paused, !measuring, !stopped else { completion(false); return }
        measuring = true
        let window = policy.probeTimeoutSec * 1000
        measureOnce([line], concurrency: 1, url: schedule.fallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: window) { [weak self] out in
            guard let self = self else { return }
            self.measuring = false
            guard !self.stopped else { return }
            guard let out = out else { completion(false); return }   // slept under (3.1.2): no verdict
            let alive = self.answers(out, line.id)
            if alive { self.record(out, which: [line], condemn: false) }
            self.log.info("auto: \(line.remark), just left, " + (alive ? "answers its full window (\(out[line.id] ?? 0) ms): a moment, nothing is held against it"
                                                                      : "is silent through \(window) ms while another line carries: it failed"))
            completion(!alive)
        }
    }

    /// 4.0.0 — nothing answers is not yet "the lines failed". The search that begins now says in its first report that the line
    /// in use is silent, as it always did (the box must hear that the phone searches) — but the phone's own memory holds a
    /// failure against it only when its own bytes stopped in a pull: no answer from any line is the phone's network far more
    /// often than its lines, and which it was is found out when the link answers (confirm). A failure already held — its
    /// full-window probe failed — stays held. Nothing goes to the chip: a search not yet said on the screen keeps its number.
    private func silent(_ cur: Line) {
        if pullFailedNow(cur.id) { condemn(cur.id, quiet: true); return }
        if results[cur.id] != -1 { noted.insert(cur.id) }       // a note for the report, not a failure — one already held stays held
        results[cur.id] = -1
        probedSinceReport.insert(cur.id)
    }

    /// A failover has put new connections on a line that carries: the decision's clock, the report, and — when the line left
    /// `failed` its full window (4.0.0) — the app's notice and the quiet fetch. A line that only had a moment is no news: the
    /// report says "stall", under which the box counts no failure, and nothing is fetched.
    private func failoverDone(failed: Bool) {
        // the line left was whole: whatever raised the alarm was not it, and the line taken is not asked the same question twenty
        // seconds on — the alarm rests as long as it does when the line in use answers (no hopping between whole lines through a bad minute)
        if !failed { stallQuietUntil = max(stallQuietUntil, AutoEngine.mono() + AutoEngine.stallFalseAlarmRest) }
        silentAt = 0                                           // a line that answered a moment ago was taken: "nothing answers", if it was held, is answered
        decision.moved(now: AutoEngine.mono())
        report(trigger: AutoCalm.moveTrigger(oldLineFailed: failed), switched: true)
        if failed { store.updateTunnelState { $0.failoverAt = Date() } }
        store.saveLineHealth(health, on: network)
        if searching { updateSearching() }                      // a failover started inside a search took a line that answers: the search is over
        if failed { askFailoverFetch() }
    }

    /// The lines of one measurement of "every line": the line in use and the ones just tried first, maxAtOnce at most (a
    /// subscription holds eight to twelve; nothing here opens an unbounded number of connections in a process of 50 MiB).
    private func everyLine(first: [Line]) -> [Line] {
        var seen = Set<String>()
        var out: [Line] = []
        for l in first + lines {
            if out.count >= AutoEngine.maxAtOnce { break }
            if seen.insert(l.id).inserted { out.append(l) }
        }
        return out
    }

    /// Every line at once (3.1.0) within sweepTimeoutMs — the failover's last step before Searching, where until 3.0.2 one more
    /// alternative was tried. Beside it, at the same time, the lines the failover has just tried (`cur` and `tried`, four at
    /// most) against the fallback target: an answer there with none from the box's target means the target is down, not the lines.
    ///   - the target is down and the line in use answers the fallback: staying (nothing was wrong with the line);
    ///   - the line in use answers in this longer window: after a stall it is pulled like in the failover — it stays when it
    ///     carries; otherwise it is left only for a FASTER line that is proved to carry first;
    ///   - it does not answer: the fastest line that does takes new connections, pulled after the move;
    ///   - nothing answers on either target: the first time, the verdict is held and every line is asked once more three seconds
    ///     on (hold, the tick — 4.0.0); the second time Searching begins, the line in use named in its first report (silent:
    ///     held as failed only when its own bytes stopped). No failure of this measurement is held against a line or
    ///     reported: nothing here says whether the lines or the phone's own network failed (confirm finds that out).
    private func sweep(cur: Line, tried: [Line], reason: String, second: Bool = false) {
        guard !measuring, !stopped else { return }
        // 4.0.0: a first look found nothing a moment ago and held its verdict — whatever sweeps now is the second look
        let secondLook = second || silentAt != 0
        silentAt = 0
        measuring = true
        let timeout = min(policy.probeTimeoutSec * 1000, AutoEngine.sweepTimeoutMs)
        let onFallback = schedule.fallback
        let control = [cur] + tried.filter { $0.id != cur.id }
        let all = everyLine(first: control)
        var out: [String: Int64] = [:]
        var fb: [String: Int64] = [:]
        var waiting = onFallback ? 1 : 2                        // both completions come back on the provider's queue: no race on these
        var sleptUnder = false                                  // 3.1.2: the phone slept under either of the two — then neither says anything
        let finish: () -> Void = { [weak self] in
            waiting -= 1
            guard waiting == 0, let self = self else { return }
            self.measuring = false
            self.onMeasured?()
            if sleptUnder {                                     // no sweep was made: nothing is built on it — the probe after the wake stands in
                // 4.0.0: …but a SECOND look the phone slept under is taken again, secondLook after the wake: the first look's verdict
                // stands until it has been looked at twice, however short the phone's wakes are
                // (due at once at the next wake — not three seconds into it again: that wait has been had)
                if secondLook, !self.stopped, !self.searching { self.silentAt = AutoEngine.mono() - AutoCalm.secondLook; self.silentRearmed = true; self.silentReason = reason }
                return
            }
            self.swept(cur: cur, control: control, all: all, out: out, fb: fb, timeout: timeout, reason: reason, second: secondLook)
        }
        measureOnce(all, concurrency: all.count, url: onFallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: timeout) { r in
            if let r = r { out = r } else { sleptUnder = true }
            finish()
        }
        if !onFallback {
            measureOnce(control, concurrency: control.count, url: Etha.probeFallbackURL, timeoutMs: timeout, keepColds: false) { r in
                if let r = r { fb = r } else { sleptUnder = true }
                finish()
            }
        }
    }

    private func swept(cur: Line, control: [Line], all: [Line], out: [String: Int64], fb: [String: Int64], timeout: Int, reason: String, second: Bool) {
        guard !stopped else { return }
        let why = "failover after \(reason)"
        if !out.values.contains(where: { $0 > 0 }), fb.values.contains(where: { $0 > 0 }) {
            schedule.fallback = true
            log.warn("auto: the probe target gave no answer on any line but the fallback answers: measuring against the fallback until the target answers again")
            record(fb, which: control, condemn: false)
            if answers(fb, cur.id) {                             // the line in use is alive: the target was the trouble
                stallQuietUntil = AutoEngine.mono() + AutoEngine.stallFalseAlarmRest
                return
            }
            let alive = control.filter { answers(fb, $0.id) }.sorted { (fb[$0.id] ?? Int64.max) < (fb[$1.id] ?? Int64.max) }
            moveToFirstThatCarries(cur: cur, answered: alive, why: why, curAlive: false) { [weak self] moved in
                guard let self = self, !moved else { return }
                if !second, self.livePolicy().lookTwice { self.hold(reason: reason, window: timeout); return }
                self.silent(cur)
                self.updateSearching(force: true, swept: true)
            }
            return
        }
        record(out, which: all, condemn: false)                  // answers kept; a failure here is neither held against a line nor reported
        guard answers(out, cur.id) else {
            sweptOn(cur: cur, all: all, out: out, curAlive: false, why: why, timeout: timeout, reason: reason, second: second)
            return
        }
        guard reason == "stall" else {
            sweptOn(cur: cur, all: all, out: out, curAlive: true, why: why, timeout: timeout, reason: reason, second: second)
            return
        }
        pull(cur, why: "s") { [weak self] got in                 // as in the failover: a line that answers after a stall is believed only when it carries
            guard let self = self else { return }
            if got.sleptUnder { return }                              // 3.1.2: the proof was slept under — no verdict on the stall, no minute's rest for the alarm
            let p = got.pull
            if let p = p, !p.carries {
                self.pullFailedAt[cur.id] = AutoEngine.mono()
                self.log.warn("auto: \(cur.remark) answers but carries nothing: the stall is real")
                self.sweptOn(cur: cur, all: all, out: out, curAlive: false, why: why, timeout: timeout, reason: reason, second: second)
                return
            }
            self.stay(cur, reason: reason, within: timeout)
            if p?.endLetter == "w" { self.slowEscape(reason: "slow under a stall") }
        }
    }

    /// The sweep's end, once it is known whether the line in use is alive.
    private func sweptOn(cur: Line, all: [Line], out: [String: Int64], curAlive: Bool, why: String, timeout: Int, reason: String, second: Bool) {
        let alive = all.filter { $0.id != cur.id && answers(out, $0.id) }.sorted { (out[$0.id] ?? Int64.max) < (out[$1.id] ?? Int64.max) }
        if curAlive {
            // 4.0.2 — a line in use that answers stays. Until 4.0.0 it was left here for any line that had answered sooner, by
            // whatever margin: one move in three, and each of them off a line that had just answered. A better line is the
            // latency rule's business — a lead that lasts, measured together — not a failover's. (The box's way back, `calm`
            // without 16: a faster line that is proved to carry takes over, as before.)
            let mine = out[cur.id] ?? Int64.max
            if livePolicy().answeringStays {
                if alive.contains(where: { (out[$0.id] ?? Int64.max) < mine }) { calmK[2] += 1 }   // counted where another line had answered sooner: until 4.0.0 that one was pulled, and taken when it carried
                stay(cur, reason: reason, within: timeout)
                return
            }
            moveToFirstThatCarries(cur: cur, answered: alive.filter { (out[$0.id] ?? Int64.max) < mine }, why: why, curAlive: true) { [weak self] moved in
                guard let self = self, !moved else { return }
                self.stallQuietUntil = AutoEngine.mono() + AutoEngine.stallFalseAlarmRest
                self.log.info("auto: \(cur.remark) answers within \(timeout) ms and nothing faster is proved to carry (\(reason)): staying")
            }
            return
        }
        moveToFirstThatCarries(cur: cur, answered: alive, why: why, curAlive: false) { [weak self] moved in
            guard let self = self, !moved else { return }
            if !second, self.livePolicy().lookTwice { self.hold(reason: reason, window: timeout); return }   // (the box's way back, `calm` without 2: a search at once)
            self.silent(cur)
            self.updateSearching(force: true, swept: true)
        }
    }

    /// The policy the last fetch brought, read from the stored subscription: what the box says NOW, for the decisions it may take
    /// back (`calm`) and for the alarm — the engine's own `policy` is the one it started with.
    private func livePolicy() -> AutoPolicy { AutoPolicy.parse(store.loadSnapshot()?.info.autoPolicy) }

    /// 4.0.0 — nothing answers is looked at twice. A sweep has found no line: the verdict is held, and the tick asks every line
    /// once more AutoCalm.secondLook on. Until then nothing is a search: no report, no call to the box, no word to the app or on
    /// the screen, nothing held against any line. In six searches of seven that began in the middle of use on Android 3.1.1 —
    /// four of five on the iPhone — a probe of the phone reached the box before the box had even heard of the search, or within
    /// two seconds after: the lines carried, and the round trip had only been slower than the window for a moment. A phone whose
    /// lines are really gone calls the box six seconds later than it used to.
    private func hold(reason: String, window ms: Int) {
        silentAt = AutoEngine.mono()
        silentRearmed = false
        silentReason = reason
        log.info("auto: no line answered within \(ms) ms (\(reason)); every line once more in \(Int(AutoCalm.secondLook)) s before anything is called a search")
    }

    /// Our link has just ANSWERED while the engine is searching — so the phone's own network is alive at this moment — and the
    /// answer brought no other lines: every line once more, at once, within failoverMs. One that answers ends the search (most
    /// searches are the phone's own network coming back). None: now it is the lines, not the network — every line goes into
    /// the report as failed, made this second, and the box is called again at once; it answers such a report with lines in
    /// other ranges. Within the sweep's window; once a search (SearchFetch.confirmed, which outlives this engine), and with more
    /// lines than maxAtOnce the report names the ones measured — the box takes "every line" only when it names all but one of the
    /// lines the phone holds. (The first form of 3.1.0 made that
    /// report at the search's start, from one measurement taken while nothing said whether the phone was online: a lift would
    /// have read as "every line failed".)
    /// `lookOnly` (3.1.2): the link's answer is from before a sleep — the lines are measured, one that answers ends the search,
    /// and when none does nothing is told and nothing is spent: the next answer of the link is the moment for that.
    private func confirm(lookOnly: Bool = false) {
        guard let cur = line(current), !measuring, !stopped, searching else { return }
        let all = everyLine(first: [cur])
        let told = pacing.search.confirmed || lookOnly
        measuring = true
        // the window of the sweep, not of the failover: a signal that has just come back — the link has answered — may need more than
        // a second and a half for a line's first request, and "every line failed" must not rest on the shortest window in the engine
        let window = min(policy.probeTimeoutSec * 1000, AutoEngine.sweepTimeoutMs)
        // beside it, as in the sweep, a few lines against the fallback target: no answer from the box's target and one from the
        // fallback means the target is down, not the lines — and the box is not to be told that every line failed for that
        let onFallback = schedule.fallback
        let control = Array(all.prefix(AutoEngine.backups + 1))
        var out: [String: Int64] = [:]
        var fb: [String: Int64] = [:]
        var waiting = onFallback ? 1 : 2                        // both completions come back on the provider's queue: no race on these
        var sleptUnder = false                                  // 3.1.2: the phone slept under either of the two — then neither says anything
        let finish: () -> Void = { [weak self] in
            waiting -= 1
            guard waiting == 0, let self = self else { return }
            self.measuring = false
            self.onMeasured?()
            if sleptUnder { return }                            // no look was had: the box is told nothing; the link's next answer is the next moment
            self.confirmed(all: all, control: control, out: out, fb: fb, told: told, lookOnly: lookOnly)
        }
        measureOnce(all, concurrency: all.count, url: onFallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: window) { r in
            if let r = r { out = r } else { sleptUnder = true }
            finish()
        }
        if !onFallback {
            measureOnce(control, concurrency: control.count, url: Etha.probeFallbackURL, timeoutMs: window, keepColds: false) { r in
                if let r = r { fb = r } else { sleptUnder = true }
                finish()
            }
        }
    }

    /// The confirmation's measurement has come back. `told`: the box has been told in this search already — then this was only a
    /// look for lines that came back (a phone put away, past the steps' ten minutes).
    /// `lookOnly`: the link's answer is from before a sleep (3.1.2) — the box is told nothing on its word; lines that wait are
    /// taken all the same when no line of the set held answers at this look (4.0.0).
    private func confirmed(all: [Line], control: [Line], out: [String: Int64], fb: [String: Int64], told: Bool, lookOnly: Bool) {
        guard !stopped, !paused, searching else { return }       // (since 3.1.2 a measurement the phone slept under never comes here, and one that does ended awake: `paused` is kept as it stood)
        var seen = out
        var among = all
        if !out.values.contains(where: { $0 > 0 }), fb.values.contains(where: { $0 > 0 }) {
            schedule.fallback = true
            log.warn("auto: the probe target gave no answer on any line but the fallback answers: measuring against the fallback until the target answers again")
            seen = fb; among = control
        }
        if let best = among.filter({ answers(seen, $0.id) }).min(by: { (seen[$0.id] ?? Int64.max) < (seen[$1.id] ?? Int64.max) }) {
            record(seen, which: among, condemn: false)
            let end: () -> Void = { [weak self] in
                guard let self = self, !self.stopped, self.searching else { return }
                if best.id != self.current, self.switchTo(id: best.id, reason: "a line answers again") {
                    self.decision.moved(now: AutoEngine.mono())
                    self.movedWhileSearching = true
                }
                self.updateSearching()                           // the search is over: forgiven, reported
            }
            // 4.0.0: with other lines waiting the rescue waits only for a line proved to carry (heldLineCarriesOrTakeNew)
            if linesPending { heldLineCarriesOrTakeNew(best) { carries in if carries { end() } } } else { end() }
            return
        }
        // 4.0.0: the link answers, no line of the set held does, and the box has already sent others: they are taken now — the
        // phone's own network is alive, so it is the lines
        // (also on a look whose link answer is from before a sleep — `lookOnly`: no line of the set held answers at this moment, and
        // a reload on the lines the box sent costs nothing then. The box is still told nothing on such an answer, below.)
        if linesPending, AutoCalm.applyNow(searchingFor: searchingFor(AutoEngine.mono()), quietFor: 0, screenOff: false, confirmedNone: true) {
            takeLines(lookOnly ? "none of the \(all.count) lines held answers after the sleep" : "the link answers and none of the \(all.count) lines held does")
            return
        }
        if told { return }
        pacing.search.noteConfirmed()                            // spent by a report that is made — not by a confirmation that found a line (which may yet carry nothing)
        saySearch()                                              // 4.0.0: it is the lines, not the phone's network: the screen is told now
        record(out, which: all, condemn: false, note: true)      // nothing held against a line; every one of them goes into this report
        report(trigger: "search", switched: false)
        log.warn("auto: the link answers and none of \(all.count) lines does: the box is told that every line failed")
        askFetch("search", now: AutoEngine.mono())
    }

    /// The tunnel reloaded on lines a search's fetch brought (3.1.0): they are measured before anything else, at once, and the
    /// fastest takes new connections (start() has already put them on the first). When none answers nothing more is done
    /// here: the first pass and the failover follow in their own time.
    private func measureNew() {
        let which = Array(startNew.prefix(AutoEngine.maxAtOnce))
        startNew = []
        guard !which.isEmpty, !measuring, !stopped else { return }
        measuring = true
        measureOnce(which, concurrency: which.count, url: schedule.fallback ? Etha.probeFallbackURL : Etha.probeURL,
                    timeoutMs: min(policy.probeTimeoutSec * 1000, AutoEngine.sweepTimeoutMs)) { [weak self] out in
            guard let self = self else { return }
            self.measuring = false
            self.onMeasured?()
            guard !self.stopped else { return }
            guard let out = out else { self.startNew = which; return }   // no measurement (3.1.2: the phone slept under it): the new lines are measured at the next tick
            self.record(out, which: which, condemn: false)
            guard let best = which.filter({ self.answers(out, $0.id) }).min(by: { (out[$0.id] ?? Int64.max) < (out[$1.id] ?? Int64.max) }) else {
                self.log.warn("auto: none of the \(which.count) line(s) the box just gave answers yet")
                return
            }
            self.log.info("auto: the box's new lines answer; the fastest is \(best.remark)")
            if best.id != self.current, self.switchTo(id: best.id, reason: "the fastest of the lines the box just gave") { self.decision.moved(now: AutoEngine.mono()) }
        }
    }

    // MARK: the fetch while cut (3.1.0)

    /// The subscription is wanted again. A search's call is paced by SearchFetch — the provider's, it outlives this engine —
    /// and nothing is asked while the phone sleeps.
    private func askFetch(_ reason: String, now: Double) {
        guard let ask = onWantFetch, !fetchOut, !stopped, !paused else { return }
        fetchOut = true
        fetchSince = watch()                                    // 3.1.2: its answer counts from here (onFetched)
        if reason == "search" {
            fetchEpisode = pacing.search.started(now: now, policy: policy)
            searchFetchBefore = pacing.lastSearchFetchAt
            pacing.lastSearchFetchAt = now
        }
        ask(reason)
    }

    /// One quiet fetch after a failover, so the box hears of the dead line soon and the lines are fresh — at most one in ten
    /// minutes, whatever reloads come between.
    private func askFailoverFetch() {
        let now = AutoEngine.mono()
        guard now - pacing.lastFailoverFetchAt >= AutoEngine.failoverFetchGap, !searching, !paused else { return }
        pacing.lastFailoverFetchAt = now
        askFetch("failover", now: now)
    }

    /// The fetch the engine asked for has ended. `answered` true: the box gave its own word (its lines, or its refusal); false:
    /// no way reached it; nil: no fetch was made — the app is on screen and fetches by itself, the tunnel's memory was too near
    /// its limit, or the tunnel no longer fetches in this session — and the next is asked for soon, counting as nothing.
    func fetchDone(reason: String, answered: Bool?) {
        fetchOut = false
        if answered != true { fetchSince = nil }                // no answer of the link will follow this call (3.1.2)
        guard reason == "search" else { return }
        let now = AutoEngine.mono()
        if let answered = answered {
            pacing.search.done(now: now, answered: answered, policy: policy, of: fetchEpisode)
        } else {
            pacing.search.skipped(now: now, policy: policy)
            pacing.lastSearchFetchAt = searchFetchBefore       // no fetch was made: the "once in ten minutes" slot is not spent
        }
    }

    /// While searching, the lines held are left in the App Group with the time (3.1.0), written again every markEvery and when
    /// the engine is stopped: whichever fetch brings other lines — the tunnel's own, the app's, the one iOS grants in the
    /// background — the engine that starts on them knows which are new. Leaving the search takes the mark away; one left by a
    /// tunnel that was switched off is too old to count a minute later (SearchFetch.markFresh).
    private func markSearching(_ on: Bool, force: Bool = false) {
        guard !stopped else { return }
        let now = AutoEngine.mono()
        if on, !force, now - markedAt < AutoEngine.markEvery { return }
        markedAt = now
        let mark = on ? SearchFetch.mark(now: Int64(AutoEngine.wall()), held: lines.map { $0.label }) : nil
        store.updateTunnelState { $0.searchMark = mark }
    }

    /// The line failed for good within this session: its result and its memory say so (its retry backs off).
    private func condemn(_ id: String, quiet: Bool = false) {
        let again = results[id] == -1 && !noted.contains(id)   // already held as failed this episode: one failure on the memory, not two (2.1.2) — a note is not that
        noted.remove(id)
        results[id] = -1
        if !again { health.failed(label(id), now: AutoEngine.wall(), policy: policy) }
        probedSinceReport.insert(id)
        if id == current, !quiet { tellLatency() }             // `quiet`: a search is about to begin, and the chip waits for it to be said (4.0.0)
    }

    /// Searching: a step over every line in turn (two lines). The first to answer takes new connections; leaving the
    /// state re-seeds the trickle and forgives every line. Every tenth step on the fallback scouts the box's target.
    private func searchStep(_ ids: [String]) {
        let which = ids.compactMap { line($0) }
        guard !which.isEmpty else { return }
        searchSteps += 1
        let scout = schedule.fallback && searchSteps % 10 == 0
        // on the box's target, one step in every (lines / 2 + 1) asks the fallback instead (3.1.0): a search that holds must find
        // out by itself that it is the target that is down, not the lines — until the hold a search ended at its first step and the
        // next failover asked. That interval is about one round of the rotation (two lines a step) and never divides it evenly, so
        // the fallback step moves through the rotation and every line gets it in turn
        let other = !schedule.fallback && searchSteps % (lines.count / 2 + 1) == 0
        let url = (schedule.fallback && !scout) || other ? Etha.probeFallbackURL : Etha.probeURL
        measuring = true
        measureOnce(which, concurrency: which.count, url: url, timeoutMs: policy.probeTimeoutSec * 1000) { [weak self] out in
            guard let self = self else { return }
            guard let out = out else {
                // no measurement (3.1.2: the phone slept under it). The rotation moves past these lines all the same: taken again, a
                // pair that needs its whole window would hold the search on a phone that only wakes for seconds
                self.searchSteps -= 1                            // the step's turn (the fallback's, the scout's) is the next step's
                self.schedule.searchStepVoid(now: AutoEngine.mono(), count: which.count)
                self.measuring = false
                return
            }
            if scout {
                let back = out.values.contains { $0 > 0 }
                self.schedule.fallback = AutoSchedule.nextFallback(current: true, targetAnswered: back, fallbackAnswered: false)
                if back { self.log.info("auto: the probe target answers again; measuring against it") }
            }
            // a line answered the fallback: is it the box's target that is down, or has the phone's network simply come back? The line
            // that answered is asked on the target once, and only when the target stays silent through a line that carries do the
            // probes move to the fallback (without that question a returning network would have read as "the target is down")
            if other, let heard = which.first(where: { self.answers(out, $0.id) }) {
                self.measureOnce([heard], concurrency: 1, url: Etha.probeURL, timeoutMs: min(self.policy.probeTimeoutSec * 1000, AutoEngine.sweepTimeoutMs), keepColds: false) { [weak self] check in
                    guard let self = self else { return }
                    if let check = check, (check[heard.id] ?? -1) <= 0 {   // slept under (3.1.2): no word on the target
                        self.schedule.fallback = true
                        self.log.warn("auto: \(heard.remark) answers the fallback and not the probe target: measuring against the fallback until the target answers again")
                    }
                    self.searchStepped(which, out: out)
                }
                return
            }
            self.searchStepped(which, out: out)
        }
    }

    /// A search step's measurement has come back: nothing is held against a line; the first line that answered takes new
    /// connections, and with it the search is over.
    private func searchStepped(_ which: [Line], out: [String: Int64]) {
        measuring = false
        guard !stopped else { return }
        record(out, which: which, condemn: false)               // while searching no failure is held against a line
        schedule.searchStep(now: AutoEngine.mono(), count: which.count, policy: policy, slow: hint?.outage ?? false)
        if searchSteps % 30 == 0 { refreshHint() }
        guard let found = which.first(where: { answers(out, $0.id) }) else { return }
        let end: () -> Void = { [weak self] in
            guard let self = self, !self.stopped, self.searching else { return }
            if found.id != self.current {
                self.switchTo(id: found.id, reason: "a line answers again")
                self.decision.moved(now: AutoEngine.mono())
                self.movedWhileSearching = true
            }
            // The search ends when a line ANSWERS — not when the memory stops saying "every line is out". No failure is held against a
            // line while searching, nor by the measurement of every line that began the search, so that question is answered "no" at
            // the first step: until 3.1.0 a search that began after a failover was given up some eight seconds later, on a dead line,
            // and with it everything a search does stopped (the independent audit's second look, on Android: the same code here).
            self.updateSearching()
        }
        // 4.0.0: with other lines waiting the rescue waits only for a line proved to carry (heldLineCarriesOrTakeNew)
        if linesPending { heldLineCarriesOrTakeNew(found) { carries in if carries { end() } } } else { end() }
    }

    /// 4.0.0 — in a search, with other lines waiting (the box's rescue), a line of the set held has answered a probe. That is not
    /// enough to leave the rescue waiting: a line the network has soft-killed answers a HEAD and carries nothing (2.1.2), and the
    /// search would end on it again and again while the customer's apps ask in vain. The line is pulled. `completion(true)`: it
    /// carries — the search may end on it, and the lines wait for a quiet moment. `completion(false)`: it carries nothing, or no
    /// pull is to be had (the hour's budget, the fallback target) — the provider has been asked for the lines the box sent
    /// (takeLines), and the caller is done; or the phone slept under the pull (3.1.2) — nothing is known: the search goes on,
    /// and the lines go on waiting for its next step.
    private func heldLineCarriesOrTakeNew(_ line: Line, completion: @escaping (Bool) -> Void) {
        pull(line, why: "w") { [weak self] got in
            guard let self = self, !self.stopped else { return }
            switch got {
            case .made(let p) where p.carries:
                completion(true)
            case .made:
                self.condemn(line.id); self.pullFailedAt[line.id] = AutoEngine.mono()
                self.takeLines("\(line.remark) of the set held answers and carries nothing")
                completion(false)
            case .notMade:
                self.takeLines("\(line.remark) of the set held answers, and nothing can prove that it carries")
                completion(false)
            case .slept:
                completion(false)
            }
        }
    }

    // MARK: measuring

    /// A set of lines at once (a manual test): the box's target; nothing from it on any line and something from the
    /// fallback moves the probes to the fallback until the target answers again.
    /// `whole`: the set stands for every line (the fallback question is asked only then). nil: the phone slept under one of
    /// its measurements (3.1.2) — nothing was measured and nothing is recorded.
    private func measureSet(_ which: [Line], concurrency: Int, timeoutMs: Int, whole: Bool? = nil, completion: @escaping ([String: Int64]?) -> Void) {
        if which.isEmpty || stopped { completion([:]); return }
        let whole = whole ?? (which.count == lines.count)
        if schedule.fallback {
            let scout = which.first { $0.id == current } ?? which[0]
            measureOnce([scout], concurrency: 1, url: Etha.probeURL, timeoutMs: timeoutMs) { [weak self] one in
                guard let self = self else { completion([:]); return }
                guard let one = one else { completion(nil); return }
                let back = (one[scout.id] ?? -1) > 0
                self.schedule.fallback = AutoSchedule.nextFallback(current: true, targetAnswered: back, fallbackAnswered: false)
                if back { self.log.info("auto: the probe target answers again; measuring against it") }
                self.measureOnce(which, concurrency: concurrency, url: back ? Etha.probeURL : Etha.probeFallbackURL, timeoutMs: timeoutMs) { [weak self] out in
                    guard let self = self else { completion([:]); return }
                    guard let out = out else { completion(nil); return }
                    self.record(out, which: which); completion(out)
                }
            }
            return
        }
        measureOnce(which, concurrency: concurrency, url: Etha.probeURL, timeoutMs: timeoutMs) { [weak self] first in
            guard let self = self else { completion([:]); return }
            guard let first = first else { completion(nil); return }
            if whole, !first.isEmpty, first.values.allSatisfy({ $0 < 0 }) {
                self.measureOnce(which, concurrency: concurrency, url: Etha.probeFallbackURL, timeoutMs: timeoutMs) { [weak self] again in
                    guard let self = self else { completion([:]); return }
                    guard let again = again else { completion(nil); return }
                    let answered = again.values.contains { $0 > 0 }
                    self.schedule.fallback = AutoSchedule.nextFallback(current: false, targetAnswered: false, fallbackAnswered: answered)
                    if answered { self.log.warn("auto: the probe target gave no answer on any line; measuring against the fallback until it answers again") }
                    let out = answered ? again : first
                    self.record(out, which: which); completion(out)
                }
                return
            }
            self.record(first, which: which); completion(first)
        }
    }

    /// Two phases (2.1.1), so that no line is read while another line's handshakes run beside it: every line opens its
    /// connection and sends its first request (the cold time), up to `concurrency` at once; once every open attempt has
    /// ended — or phase1Grace after the start, whichever comes first — each open connection gets its warm request, all
    /// together (one small packet each way). A warm read that fails is tried once more on a fresh connection. The connect
    /// times go to `colds` for the report; a line whose first request got nothing is -1. nil: nothing was measured — the phone
    /// slept under it (3.1.2, SleepWatch) —, and every caller says for itself what becomes of what it wanted to know.
    private func measureOnce(_ which: [Line], concurrency: Int, url: String, timeoutMs: Int, keepColds: Bool = true, completion: @escaping ([String: Int64]?) -> Void) {
        let began = watch()
        let slots = DispatchSemaphore(value: max(1, concurrency))
        let opened = DispatchGroup()          // phase one: every open attempt ended
        let done = DispatchGroup()            // the whole measurement
        let go = DispatchSemaphore(value: 0)  // phase two may start: one signal per line
        let lock = NSLock()
        var out: [String: Int64] = [:]
        var cold: [String: Int64] = [:]
        for line in which {
            opened.enter(); done.enter()
            measureQueue.async {
                slots.wait()
                let probe = Probe(port: line.probePort, timeoutMs: timeoutMs)
                let first = probe.open(url: url)
                slots.signal()
                opened.leave()
                var warm: Int64? = nil
                if first != nil {
                    go.wait()
                    warm = probe.warm()
                    if warm == nil, probe.open(url: url) != nil { warm = probe.warm() }   // once more on a fresh connection
                }
                probe.invalidate()
                lock.lock(); out[line.id] = warm ?? -1; if let c = first { cold[line.id] = c }; lock.unlock()
                done.leave()
            }
        }
        measureQueue.async {   // the barrier between the phases
            _ = opened.wait(timeout: .now() + .milliseconds(min(AutoEngine.phase1GraceMs, timeoutMs)))
            for _ in which { go.signal() }
        }
        done.notify(queue: queue) { [weak self] in
            // 3.1.2: the phone slept under the measurement — its time limits ran out in the dark, on lines that were never really
            // asked, and an answer that did come carries the sleep in its milliseconds. That is no measurement: nil
            if let self = self, self.slept(since: began) {
                self.log.info("auto: the phone slept under a measurement of \(which.count) line(s) (the clocks \(self.apart(began)) s apart): nothing is read from it")
                // awake again — announced (resume has asked for it already) or not (the clocks alone said it): outside a search the
                // line in use is probed first; that probe stands in for whatever is dropped with this measurement. Not inside a
                // network change's settle: the pass that follows it probes the line in use at the settle's end
                let now = AutoEngine.mono()
                let settling = self.schedule.lastNetworkAt.map { now - $0 < AutoEngine.networkSettle } ?? false
                if !self.paused, !self.searching, !settling { self.schedule.wake(now: now) }
                completion(nil)
                return
            }
            if keepColds { self?.colds.merge(cold) { _, new in new } }   // the sweep's control against the fallback target is no line's connect time
            completion(out)
        }
    }

    /// Results into the engine, the memory of the network and the App Group; the line in use's number to the chip.
    /// `condemn`: whether a failure is held against the line (not from a short failover window, not while searching).
    /// `note` (3.1.0): a failure not held against the line still goes into the engine's results and the next report — a
    /// measurement of every line that found nothing is exactly what the box needs to hear.
    private func record(_ out: [String: Int64], which: [Line], condemn: Bool = true, note: Bool = false) {
        let wall = AutoEngine.wall()
        for (id, ms) in out {
            if ms > 0, pullFailedNow(id) { continue }          // it answers and carries nothing (its pull failed within the last minute): not an answer
            if ms > 0 {
                results[id] = ms
                noted.remove(id)
                health.ok(label(id), ms: ms, now: wall)
                if id == askedAgain { askedAgain = nil }       // 4.0.2: it answers — the run of failures is over, and the next one has its question again
                if id == current {
                    firstReading = true
                    recentCurrent.append((ms, AutoEngine.mono()))
                    if recentCurrent.count > AutoEngine.steadyKept { recentCurrent.removeFirst(recentCurrent.count - AutoEngine.steadyKept) }
                }
            } else if condemn {
                results[id] = ms
                noted.remove(id)
                health.failed(label(id), now: wall, policy: policy)
            } else if note {
                if results[id] != -1 { noted.insert(id) }       // a line already held as failed stays held
                results[id] = ms
            } else {
                continue
            }
            probedSinceReport.insert(id)
        }
        let snapshot = results
        store.updateTunnelState { $0.results = snapshot; $0.lastRoundAt = Date() }
        if which.count > 1 {
            let summary = which.sorted { $0.order < $1.order }
                .map { l in "\(l.remark)=\(out[l.id].map { $0 > 0 ? "\($0)ms" : "failed" } ?? "?")" }.joined(separator: ", ")
            log.info("auto: measured \(out.count) lines: \(summary)")
        } else if let l = which.first {
            log.info("auto: \(l.remark) \(out[l.id].map { $0 > 0 ? "\($0) ms" : "failed" } ?? "?")")
        }
        if which.contains(where: { $0.id == current }) { tellLatency() }
    }

    // MARK: deciding

    /// New connections take the line now; what is open stays where it is.
    @discardableResult
    private func switchTo(id: String, reason: String) -> Bool {
        guard !stopped, let l = line(id) else { return false }
        do {
            try LibXrayBridge.balancerOverride(api: "127.0.0.1:\(apiPort)", balancer: Etha.autoBalancerTag, target: XrayConfigBuilder.lineTag(id))
        } catch {
            log.error("auto: the balancer refused \(l.remark): \(error)")
            return false
        }
        current = id
        askedAgain = nil                                       // 4.0.2: another line in use: whatever run of failures there was is over
        passRateKbps = 0
        recentCurrent.removeAll()
        // 3.1.1: what is open stays on the line that was left, and may go on asking it in vain: that is no stall of this one
        forgiveStall()
        stallQuietUntil = max(stallQuietUntil, AutoEngine.mono() + AutoEngine.stallAfterSwitch)
        log.info("auto: new connections take \(l.remark) (\(reason))")
        onSwitch(l, reason)
        tellLatency()
        return true
    }

    /// The second look (2.1.3): numbers taken apart are not comparable — a probe alone on an idle link pays the radio's wake-up — so
    /// before any move by latency the line in use and the candidate are measured together, and the decision sees those numbers.
    private func decide(_ phase: AutoDecision.Phase, reason: String) -> Bool {
        let candidates = lines.map { AutoDecision.Candidate(id: $0.id, ms: results[$0.id] ?? 0, order: $0.order) }
        guard let cur = candidates.first(where: { $0.id == current }) else { return false }
        guard let stale = AutoDecision.best(candidates.filter { $0.id != current }), !measuring,
              AutoDecision.worthASecondLook(phase: phase, currentMs: cur.ms, bestMs: stale.ms, policy: policy),
              !(phase == .first && decision.firstSwitchDone),
              let curLine = line(current), let candLine = line(stale.id) else { return decideNow(phase, reason: reason, lookedAt: nil) }
        measuring = true
        let before = (cur.ms, stale.ms)
        let timeout = (phase == .first ? min(policy.probeTimeoutSec, AutoEngine.firstPassTimeoutSec) : policy.probeTimeoutSec) * 1000
        let back0 = payload().down
        measureOnce([curLine, candLine], concurrency: 2, url: schedule.fallback ? Etha.probeFallbackURL : Etha.probeURL, timeoutMs: timeout) { [weak self] out in
            guard let self = self else { return }
            self.measuring = false
            guard let out = out else { return }                 // no measurement (3.1.2: the phone slept under it): no move on the numbers taken apart
            let backBytes = self.backSince(back0)               // 4.0.2: what the tunnel handed back to the phone's apps while the two were measured
            // 4.0.2 — the line in use failed in the look (a full window, at a pass's end): asked again first. It answers: its answer
            // is kept and nothing moves this pass — the two numbers were not taken together after all
            if phase != .first, curLine.id == self.current, (out[curLine.id] ?? 0) < 0, self.asksAgain(curLine.id, backBytes: backBytes) {
                self.askAgain(curLine, backBytes: backBytes) { [weak self] ms in
                    guard let self = self else { return }
                    var read = out
                    if let ms = ms { read[curLine.id] = ms }
                    self.record(read, which: [curLine, candLine])
                    if ms == nil, (self.results[self.current] ?? 0) < 0 { self.failover(reason: "probe", currentFailed: true) }
                }
                return
            }
            self.record(out, which: [curLine, candLine])
            self.log.info("auto: a second look, together: \(curLine.remark)=\(self.results[curLine.id] ?? 0) \(candLine.remark)=\(self.results[candLine.id] ?? 0) (apart they read \(before.0) and \(before.1))")
            if (self.results[self.current] ?? 0) < 0 {           // the line in use failed in the look: the failover's own path (its fetch, its report)
                self.failover(reason: "probe", currentFailed: true)
                return
            }
            if self.decideNow(phase, reason: reason, lookedAt: stale.id) {   // a move made here without a pull: reported like one made with it
                self.movedInPass = true
                self.report(trigger: "auto", switched: true)
            }
            if self.searching { self.updateSearching() }        // a manual test inside a search whose second look found a line: the search is over (a pull still out ends it at its own end)
        }
        return false
    }

    private func decideNow(_ phase: AutoDecision.Phase, reason: String, lookedAt: String?) -> Bool {
        let candidates = lines.map { AutoDecision.Candidate(id: $0.id, ms: results[$0.id] ?? 0, order: $0.order) }
        guard let cur = candidates.first(where: { $0.id == current }) else { return false }
        if let looked = lookedAt, cur.ms >= 0, let lead = AutoDecision.best(candidates.filter { $0.id != current }), lead.id != looked {
            log.info("auto: \(name(lead.id)) leads by a reading taken apart: no move this pass")   // before the decision's clocks move
            return false
        }
        guard let target = decision.target(now: AutoEngine.mono(), phase: phase, current: cur, candidates: candidates, policy: policy) else { return false }
        // the candidate is pulled before the move (2.1.2): a line that answers but carries nothing is condemned instead, and the move,
        // when it comes, is reported on its own; with no pull to make (the budget spent, the pull off) the move is now, as before
        guard let cand = line(target), !measuring, pullAllowed(AutoEngine.mono()) else { return switchTo(id: target, reason: reason) }
        pull(cand, why: "w") { [weak self] got in
            guard let self = self else { return }
            let p = got.pull
            if got.sleptUnder, cur.ms >= 0 {                          // 3.1.2: the proof was slept under and the line in use is well: no move on a reading alone
                self.log.info("auto: the phone slept under the pull of \(cand.remark): no move this pass")
                if phase == .first { self.decision.firstSwitchDone = false }   // the first pass's one correction is not spent on it
                return
            }
            if p?.carries == false {
                self.log.warn("auto: \(cand.remark) answers but carries nothing: no move")
                self.condemn(cand.id); self.pullFailedAt[cand.id] = AutoEngine.mono()
                if phase == .first { self.decision.firstSwitchDone = false }   // the first pass's one correction is not spent on it
                if cur.ms < 0 { self.failover(reason: "probe", currentFailed: true) }   // the line in use had failed its probe: the next alternative, or Searching
                return
            }
            if p?.endLetter == "w", cur.ms >= 0 {               // a slow line wins no move by its ping (it may be the one a slow escape just left)
                self.log.info("auto: \(cand.remark) answers faster but carries slowly: no move")
                return
            }
            if self.switchTo(id: target, reason: reason) {
                self.decision.moved(now: AutoEngine.mono())
                self.report(trigger: "auto", switched: true)
            }
            if self.searching { self.updateSearching() }        // a manual test inside a search took a line that answers: the search is over now, not at that line's turn in the rotation
        }
        return false
    }

    // MARK: the pull (2.1.2)

    /// The budget: at most pullCapPerHour pulls in any hour; none while the policy says 0 or the probes run against the fallback
    /// (the blob is the box's).
    private func pullAllowed(_ now: Double) -> Bool {
        if policy.pullKb <= 0 || policy.pullCapPerHour <= 0 || schedule.fallback { return false }
        pacing.pullTimes.removeAll { now - $0 > AutoEngine.pullHour }
        return pacing.pullTimes.count < policy.pullCapPerHour
    }

    /// What a pull came to (3.1.2; an optional until 3.1.1 — where a pull the phone had slept under read as one that carried nothing).
    private enum Pulled {
        case made(LineReport.Pull)      // a pull was made: this is how it went
        case notMade                    // none could be made: the hour's budget is spent, the pull is off, something else is measuring
        case slept                      // the phone slept under it, or sleeps now: nothing is known of the line and nothing is read from it
        var pull: LineReport.Pull? { if case .made(let p) = self { return p }; return nil }
        var sleptUnder: Bool { if case .slept = self { return true }; return false }
    }

    /// pullKb KB of the box's blob through the line (Probe.pull). `.made`: the pull carries when every byte came, or the window
    /// (pullWinSec) ran out with bytes still coming — slow, never condemned for its speed —, and does not when the line answers but
    /// carries nothing: the bytes stopped for stallSec, or nothing came at all. `.notMade`: no pull was made (the budget spent, the
    /// pull off, something else measuring). `.slept` (3.1.2): the phone slept under it or sleeps now — no word on the line, nothing
    /// for the report; a pull that was begun keeps its slot of the hour's budget. Every pull made goes into the next report. Off the
    /// queue, back on it; `measuring` holds the trickle meanwhile.
    private func pull(_ line: Line, why: String, completion: @escaping (Pulled) -> Void) {
        let now = AutoEngine.mono()
        guard !stopped, !measuring else { completion(.notMade); return }
        guard !paused else { completion(.slept); return }       // asleep (3.1.2): a pull begun now could only be slept under — none is begun, no slot is spent
        guard pullAllowed(now) else { completion(.notMade); return }
        pacing.pullTimes.append(now)
        measuring = true
        let want = policy.pullKb, winMs = policy.pullWinSec * 1000, idleMs = max(policy.stallSec * 1000, AutoEngine.pullIdleMinMs)
        let began = watch()
        measureQueue.async {
            let probe = Probe(port: line.probePort, timeoutMs: winMs)
            let r = probe.pull(url: Etha.pullURL, wantKb: want, winMs: winMs, idleMs: idleMs)
            probe.invalidate()
            self.queue.async {
                self.measuring = false
                guard !self.stopped else { return }                       // a stopped engine (a reload made a new one) decides nothing more
                // 3.1.2: the phone slept under the pull — its bytes stopped because everything did. Nothing for the report, nothing
                // held against the line (the hour's budget keeps the slot)
                if self.slept(since: began) {
                    self.log.info("auto: the phone slept under a pull through \(line.remark) (the clocks \(self.apart(began)) s apart): nothing is read from it")
                    completion(.slept)
                    return
                }
                let pull = LineReport.Pull(label: line.label, got: r.gotKb, want: want, ms: r.ms, why: why, end: r.end)
                self.pulls.append(pull)
                if self.pulls.count > LineReport.maxPulls { self.pulls.removeFirst(self.pulls.count - LineReport.maxPulls) }
                self.lastPull = (line.id, AutoEngine.mono(), pull.carries)
                let verdict: String
                switch pull.endLetter {
                case "f": verdict = "it carries"
                case "w": verdict = r.gotKb > 0 ? "slow, but it carries" : "nothing came in the window"
                case "i": verdict = "the bytes stopped: it answers but carries nothing"
                default: verdict = "no answer"
                }
                self.log.info("auto: pulled \(r.gotKb) of \(want) KB through \(line.remark) in \(r.ms) ms (\(why)): \(verdict)")
                completion(.made(pull))
            }
        }
    }

    /// The line in use carries, but slowly — its pull ran out of its window with bytes still coming: the best alternative is pulled at
    /// once, and new connections move only to a line that proves faster, every byte within the window. A slow or dead alternative
    /// leaves things as they are: a slow network is nobody's fault, and churning through the lines would only hurt (2.1.2).
    private func slowEscape(reason: String) {
        let mine = label(current)
        let labels = lines.map { $0.label }
        guard let cur = line(current),
              let altLabel = health.bestKnown(labels, except: mine)
                ?? (hint?.arrange(labels) ?? labels).first(where: { $0 != mine && !health.isDead($0) && !(hint?.dead.contains($0) ?? false) }),
              let altId = idOf[altLabel], let alt = line(altId) else { return }
        pull(alt, why: "w") { [weak self] got in
            guard let self = self, let p = got.pull else { return }
            if p.endLetter == "f" {
                self.log.info("auto: \(alt.remark) carries every byte within the window where \(cur.remark) was slow (\(reason)): moving")
                self.switchTo(id: alt.id, reason: "faster than \(cur.remark)")
                self.decision.moved(now: AutoEngine.mono())
                self.report(trigger: "auto", switched: true)
                self.store.saveLineHealth(self.health, on: self.network)
            } else if !p.carries {
                self.condemn(alt.id); self.pullFailedAt[alt.id] = AutoEngine.mono()
            } else {
                self.log.info("auto: \(alt.remark) is slow too (\(reason)): staying on \(cur.remark) — a slow network")
            }
        }
    }

    /// Connect: the line the first pass picked is pulled once — a line pulled on its way in (the first pass's correction) is not pulled
    /// again; one that carries nothing is left for the best alternative, which is pulled before the move.
    private func connectPull(retries: Int = 25) {
        guard connectPullDue else { return }              // a wake runs the first pass again; the pull is once per Connect and per network change
        if measuring {                                     // the first pass's second look (2.1.3) or its candidate's pull is in flight: in a second
            if retries > 0 { queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.connectPull(retries: retries - 1) } }
            return
        }
        connectPullDue = false
        guard let cur = line(current) else { return }
        if let lp = lastPull, lp.id == current, AutoEngine.mono() - lp.at < AutoEngine.pullFresh { return }
        pull(cur, why: "c") { [weak self] got in
            guard let self = self else { return }
            if got.sleptUnder { self.connectPullDue = true; return }   // 3.1.2: slept under — owed still, and made at the end of the next first pass
            guard let p = got.pull else { return }
            if !p.carries {
                self.log.warn("auto: \(cur.remark) answers but carries nothing right after Connect: leaving it")
                self.condemn(cur.id)
                self.failover(reason: "pull", currentFailed: true, pullFailedToo: true)
            } else if p.endLetter == "w" {
                self.slowEscape(reason: "slow right after Connect")
            }
        }
    }

    /// Our link answered (the app's fetch: on open, hourly, after a failover, while searching): the box's advice is fresh. The line
    /// in use the box now calls dead for this network is pulled — the phone's own evidence wins: a line that carries stays — and
    /// left for a live one when it carries nothing; a subscription the box had called ended is back.
    /// `own` (3.1.2): the answer is to the engine's own call (the tunnel's fetch) — it counts from the moment that call was made
    /// (an engine made while the call was out knows no such moment: from now, like the app's).
    func onFetched(own: Bool = false) {
        if store.tunnelState.lineReport == nil {              // the fetch spent the header: the pulls it carried are delivered
            pulls.removeFirst(min(reportedPulls, pulls.count))
            reportedPulls = 0
        }
        if expired {
            expired = false
            store.updateTunnelState { $0.expired = nil }
            log.info("auto: the link answers again: the subscription is back")
            samples.removeAll(); rateSamples.removeAll(); stallSamples.removeAll(); stallFloor = nil   // nothing was sampled meanwhile: no stall read across the gap
            schedule.freshen(now: AutoEngine.mono(), order: order()); probesThisPass = 0
        }
        let before = hint
        refreshHint()
        // 3.1.0: the link answered while no line does, and brought the same lines — the phone's own network is alive at this moment:
        // every line is measured once more (confirm, at the next tick); the box is told once a search
        // 3.1.2: …and since when the answer stands. The engine's own call (`own`): from the moment the call was made — the phone
        // may have slept between the call and this. The app's fetch (its "fetched" message): from now — and it leaves the own
        // call's moment alone, for that call may still be out
        if searching { confirmDue = true; confirmSince = (own ? fetchSince : nil) ?? watch() }
        if own { fetchSince = nil }
        guard let advice = hint, !searching, !schedule.fallback, !measuring else { return }
        let mine = label(current)
        guard advice.dead.contains(mine), !(advice == before && deadPulledFor == advice) else { return }
        deadPulledFor = advice
        if let lp = lastPull, lp.id == current, AutoEngine.mono() - lp.at < AutoEngine.pullFresh { return }   // judged seconds ago (a failover's fetch follows its pull)
        guard let cur = line(current) else { return }
        let labels = lines.map { $0.label }
        guard labels.contains(where: { $0 != mine && !health.isDead($0) && !advice.dead.contains($0) }) else { return }   // nowhere better to go
        pull(cur, why: "h") { [weak self] got in
            guard let self = self else { return }
            if got.sleptUnder { self.deadPulledFor = nil; return }   // 3.1.2: slept under — owed still, and asked again at the link's next answer with this advice
            guard let p = got.pull else { return }
            if !p.carries {
                self.log.warn("auto: the box calls \(cur.remark) dead on this network and it carries nothing: leaving it")
                self.condemn(cur.id)
                self.failover(reason: "hint", currentFailed: true, pullFailedToo: true)
            } else {
                self.log.info("auto: the box calls \(cur.remark) dead on this network but it carries: staying")
            }
        }
    }

    /// The box's word that the subscription ended (a signed 403 on the app's fetch): nothing is probed until a fetch answers again
    /// (the app refreshes on its own; a renewal is the same link); the state says so.
    func onExpired() {
        guard !expired else { return }
        expired = true
        store.updateTunnelState { $0.expired = true }
        log.warn("auto: the box says the subscription ended; nothing to look for until the link answers again")
    }

    /// The line in use's time to the App Group: the app's chip.
    private func tellLatency() {
        let latest = results[current] ?? 0
        if latest <= 0, !firstReading { return }   // before the first answer after Connect the chip stays "Connecting…", whatever a probe did (2.1.1)
        if latest <= 0, searching, !searchSaid { return }   // 4.0.0: a search not yet said on the screen (saySearch) keeps the chip's last number too
        let ms = AutoDecision.steady(recentCurrent, latest: latest, now: AutoEngine.mono(), window: AutoEngine.steadyWindow)   // the best recent reading (2.1.3)
        store.updateTunnelState { $0.latencyMs = ms; $0.latencyAt = Date() }
    }

    /// What was measured since the last report — the lines probed, not the ones waiting their retry with an old
    /// result — kept for the next fetch (the header X-Etha-Lines), with the pass's best download rate.
    private func report(trigger: String, switched: Bool) {
        let inUse = line(current)?.remark
        var coldByRemark: [String: Int64] = [:]
        for l in lines where probedSinceReport.contains(l.id) { if let c = colds[l.id], c > 0 { coldByRemark[l.remark] = c } }
        let pulled = pulls
        let header = LineReport.build(now: Date(), trigger: trigger, inUseRemark: inUse, switched: switched,
                                      results: lines.map { ($0.remark, probedSinceReport.contains($0.id) ? (results[$0.id] ?? 0) : 0) }, rateKbps: passRateKbps,
                                      colds: coldByRemark, pulls: pulled)
        if let h = header {
            // 4.0.2: with what the two rules did since this engine started — totals, so that the box may take the last of each start
            let kept = LineReport.withPhone(LineReport.withCalm(h, k: calmK, since: calmSince), net: !networkDown, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)   // 3.1.1: what the phone itself was like
            store.updateTunnelState { $0.lineReport = kept }; probedSinceReport.removeAll(); reportedPulls = pulled.count
        }   // the header is replaced at every pass end: the pulls stay until a fetch has carried one (onFetched)
    }

    /// The box's latest advice (the app's refetch while searching brings a fresh hint): the outage flag follows it.
    private func refreshHint() {
        guard let fresh = Hint.parse(store.loadSnapshot()?.info.hint) else { return }
        if fresh == hint { return }
        hint = fresh
        if searching {
            let outage = fresh.outage
            store.updateTunnelState { $0.outage = outage }
            log.info("auto: the box's advice changed while searching (outage: \(outage))")
        }
    }

    /// Searching = nothing answers: every line failed this session or waits its retry, the line in use among the failed
    /// (LineHealth.allOut) — or the failover exhausted its alternatives (`force`). Before entering it the line in use is
    /// probed against the fallback once: an answer there means the target is down, not the lines, and the probes move to
    /// the fallback. Entering turns the clock to the search pace; leaving re-seeds it, forgives every line and reports.
    private func updateSearching(force: Bool = false, swept: Bool = false) {
        guard !measuring else { return }
        let labels = lines.map { $0.label }
        let dead = force || health.allOut(labels, current: label(current), result: { self.resultOf(label: $0) })
        if dead, !searching, !schedule.fallback, !swept, let cur = line(current) {   // `swept`: the sweep has just asked the fallback, beside its own measurement
            measuring = true
            measureOnce([cur], concurrency: 1, url: Etha.probeFallbackURL, timeoutMs: policy.probeTimeoutSec * 1000) { [weak self] out in
                guard let self = self else { return }
                self.measuring = false
                guard let out = out else { return }             // no measurement (3.1.2: the phone slept under it): no search begins on it
                if let ms = out[cur.id], ms > 0 {
                    self.schedule.fallback = true
                    self.results[cur.id] = ms
                    self.health.ok(self.label(cur.id), ms: ms, now: AutoEngine.wall())
                    self.tellLatency()
                    self.log.warn("auto: the probe target gave no answer on any line but the fallback answers on \(cur.remark): measuring against the fallback until the target answers again")
                } else {
                    self.enterSearching(true)
                }
            }
            return
        }
        if dead != searching { enterSearching(dead, swept: swept) }
    }

    private func enterSearching(_ on: Bool, swept: Bool = false) {
        searching = on
        searchSaid = false
        let outage = on && (hint?.outage ?? false)
        log.info(on ? "auto: no line answers — searching\(outage ? " (the box says this network blocks every line right now)" : "")" : "auto: a line answers again")
        let now = AutoEngine.mono()
        if on {
            searchSteps = 0
            movedWhileSearching = false
            confirmDue = false
            // a search that begins within SearchFetch.resumeWithin of the last one's end — the tunnel reloaded on lines the box sent
            // and they do not answer either; a line answered for a moment — is the same search: its calls keep their pace, and its
            // ten-minute rules (the steps', the calls') count from its own beginning
            pacing.search.began(now: now)
            schedule.searchingBegan(now: now, firstAt: swept ? now + AutoEngine.searchFirstStep : nil, since: pacing.search.beganAt)   // every line has just been measured: the first step a few seconds on
            // 4.0.0: the App Group is told once the search's clock is set. `searching` at once — the app's own fetches follow it —;
            // `searchSaid`, what the screen says, once THIS search has lasted or is confirmed: most searches are the phone's own
            // network for a few seconds, and saying each of them made the app look as if it kept connecting and disconnecting.
            // A search the screen had been told of, whose engine was replaced by a reload on other lines a moment ago, and they do
            // not answer either: the same outage — it is not hidden again (once: the next search is judged by itself)
            searchEnteredWall = AutoEngine.wall()
            searchEnteredAt = now
            let carried = now - pacing.saidLeftAt <= AutoEngine.saidCarry
            if carried { pacing.saidLeftAt = -1_000_000 }
            searchSaid = carried || AutoCalm.shown(searchingFor: 0, confirmed: pacing.search.confirmed)
            let said = searchSaid
            store.updateTunnelState { $0.searching = true; $0.outage = outage; $0.searchSaid = said }
            markSearching(true, force: true)
            report(trigger: "search", switched: false)         // names the line in use, as before 3.1.0: whether it is the lines or the phone's network is not known yet (confirm)
            let watched = now - watchedAt < AutoEngine.watchedFor
            if pacing.search.due(now: now), pacing.search.allowed(now: now, warm: false, watched: watched, lastStart: pacing.lastSearchFetchAt) {
                askFetch("search", now: now)                   // the report is in the App Group: the fetch carries it
            }
        } else {
            store.updateTunnelState { $0.searching = false; $0.outage = false; $0.searchSaid = nil }
            // 3.1.1: what the apps asked in vain while no line answered still waits; the line that answers again is not judged by it
            forgiveStall()
            stallQuietUntil = max(stallQuietUntil, now + AutoEngine.stallAfterSwitch)
            markSearching(false)
            confirmDue = false
            pacing.search.ended(now: now)
            health.forgive()                                   // what failed during the outage may well pass now
            schedule.reseed(now: now, order: order(), policy: policy, draw: Double.random(in: 0..<1))
            probesThisPass = 0
            report(trigger: "search", switched: movedWhileSearching)
            movedWhileSearching = false
        }
        store.saveLineHealth(health, on: network)
    }
}
