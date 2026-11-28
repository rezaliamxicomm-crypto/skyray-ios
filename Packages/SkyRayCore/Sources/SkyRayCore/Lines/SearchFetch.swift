import Foundation

/// When the subscription is fetched again while no line answers (3.1.0) — pure, the same in both apps (the Android app's
/// handler/SearchFetch). Until 3.0.2 the iPhone app fetched once when it saw the tunnel searching and then every
/// searchFetchSec, whether the call had reached the box or not — and only while the app was open: the tunnel itself never
/// fetched. From 3.1.0 the tunnel makes these calls by itself when the app is not on screen (PacketTunnelProvider.tunnelFetch).
///
///   - the first call at once;
///   - a call the box did not answer is tried again after 5 s, then 10 s, then every 20 s — for the first ten minutes of
///     the search; after that every searchFetchSec, as before;
///   - a call the box answered: the next after 20 s, twice — the engine's confirmed call ("every line failed") comes
///     between them by itself, and the box gives a phone that is still searching twenty seconds after its first call two
///     more lines — and after that every searchFetchSec;
///   - after those first ten minutes a call is made only while the phone is in use (traffic within warmSec, or the app on
///     screen) or once in idleEvery: a phone with no way out at all, left in a pocket, does not dial every minute for
///     hours (`allowed`).
///
/// A search is an episode, and it outlives the engine: the value is held by the tunnel's provider (iPhone) or for the whole
/// process (Android), because a fetch that brings other lines reloads the tunnel and with it the engine. A search that
/// begins within resumeWithin of the last one's end — the tunnel reloaded on the lines the box sent and they do not answer
/// either; a line answered for a moment — is the same search: its calls keep their pace and its one confirmed report stays
/// spent (`began`, `ended`). Without that every reload began anew — fetch, reload, search, fetch at once — for as long as
/// the box kept sending other lines (the independent audit of 3.1.0). A call that began in an earlier search says nothing
/// of this one (`done` with its episode). Monotonic seconds.
public struct SearchFetch: Equatable {
    public private(set) var nextAt: Double = 0
    public private(set) var failures = 0
    public private(set) var answers = 0
    public private(set) var episode = 0
    /// this search's "every line failed" has been told to the box: once a search
    public private(set) var confirmed = false
    /// when this search began (a resumed one: when it first began) — the ten-minute rules count from here
    public private(set) var beganAt: Double = 0
    private var endedAt: Double? = nil      // when the search last ended, or its engine stopped; nil while one runs (or before the first)

    /// the box's `widen_after`: a phone still searching this long after its first call is given more lines
    public static let repeatAfter: Double = 20
    /// the quick retries of an unanswered call, and the calls of a phone nobody is using, last this long into a search
    public static let earlyFor: Double = 600
    /// …after which a phone nobody is using calls this often
    public static let idleEvery: Double = 600
    /// a search that begins this soon after the last one's end is the same search
    public static let resumeWithin: Double = 120
    /// a mark left by a search counts for this long
    public static let markFresh: Double = 60

    public init() {}

    /// Searching began: the first call is due now — unless this is the last search going on (`resumeWithin`).
    public mutating func began(now: Double) {
        let resumed: Bool
        if episode > 0, let e = endedAt, now - e >= 0, now - e <= SearchFetch.resumeWithin { resumed = true } else { resumed = false }
        endedAt = nil
        if resumed { return }
        episode += 1; beganAt = now; failures = 0; answers = 0; nextAt = now; confirmed = false
    }

    /// The search ended — a line answers again — or the engine that ran it was stopped (the tunnel reloads on other lines).
    public mutating func ended(now: Double) {
        if endedAt == nil { endedAt = now }
    }

    /// The VPN was switched off (or restarted by anything but the engine's own fetch) while searching: the search is over for
    /// good — the next one is new, and calls at once. (Android; on the iPhone a new tunnel starts with a new value.)
    public mutating func reset() {
        endedAt = nil
        nextAt = 0
    }

    /// A call is being made: nothing else is due until it ends (`done`, which takes the episode this returns).
    @discardableResult
    public mutating func started(now: Double, policy: AutoPolicy) -> Int {
        nextAt = now + Double(policy.searchFetchSec)
        return episode
    }

    /// A call ended. `answered`: the box gave its own word (its lines, or its refusal) — not: no way reached the box. `of`: the
    /// episode `started` returned; a call of an earlier search changes nothing.
    public mutating func done(now: Double, answered: Bool, policy: AutoPolicy, of: Int? = nil) {
        if let of = of, of != episode { return }
        let every = Double(policy.searchFetchSec)
        if answered {
            failures = 0; answers += 1
            nextAt = now + (answers <= 2 ? min(SearchFetch.repeatAfter, every) : every)
        } else {
            failures += 1
            let early = now - beganAt <= SearchFetch.earlyFor
            nextAt = now + (early ? min(every, failures == 1 ? 5 : failures == 2 ? 10 : 20) : every)
        }
    }

    /// A call was due and none was made (the app is on screen and fetches by itself, or the tunnel's memory is too near its
    /// limit): asked again in repeatAfter, and neither an answer nor a failure is counted.
    public mutating func skipped(now: Double, policy: AutoPolicy) {
        nextAt = now + min(SearchFetch.repeatAfter, Double(policy.searchFetchSec))
    }

    /// The engine has told the box that every line failed: not again in this search.
    public mutating func noteConfirmed() { confirmed = true }

    public func due(now: Double) -> Bool { now >= nextAt }

    /// May a call that is due be made now? Freely for the first ten minutes of the search; after that while the phone is in use
    /// (`warm`: traffic within warmSec; `watched`: the app on screen), or when the last call began idleEvery ago.
    public func allowed(now: Double, warm: Bool, watched: Bool, lastStart: Double) -> Bool {
        now - beganAt <= SearchFetch.earlyFor || warm || watched || now - lastStart >= SearchFetch.idleEvery
    }

    /// What a searching engine leaves in the store (at the search's start, every twenty seconds, and right before its own
    /// reload): when (wall seconds), and the labels it holds. Whichever fetch then brings other lines, the engine that starts
    /// on them knows which are new.
    public static func mark(now: Int64, held: [String]) -> String { "\(now)|\(held.joined(separator: ","))" }

    /// The labels among `now` that the mark does not name — the lines the box has just given — or none when the mark is
    /// older than markFresh, from the future, names no line, or is no mark.
    public static func newSince(mark: String?, now labels: [String], at nowSec: Int64) -> [String] {
        guard let mark = mark, let bar = mark.firstIndex(of: "|"), bar != mark.startIndex,
              let at = Int64(mark[..<bar]), nowSec - at >= 0, Double(nowSec - at) <= markFresh else { return [] }
        let held = Set(mark[mark.index(after: bar)...].split(separator: ",").map(String.init))
        if held.isEmpty { return [] }
        return labels.filter { !held.contains($0) }
    }
}
