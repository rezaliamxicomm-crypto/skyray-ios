import Foundation

/// When the subscription is fetched again while no line answers (3.1.0) — pure, the same in both apps (the Android app's
/// handler/SearchFetch). Until 3.0.2 the iPhone app fetched once when it saw the tunnel searching and then every
/// searchFetchSec, whether the call had reached the box or not — and only while the app was open: the tunnel itself never
/// fetched. From 3.1.0 the tunnel makes these calls by itself when the app is not on screen (TunnelFetch).
///
///   - the first call at once (the engine has just measured every line: the report it carries is whole);
///   - a call the box did not answer is tried again after 5 s, then 10 s, then every 20 s — for the first ten minutes of
///     the search; after that every searchFetchSec, as before (a phone with no way out at all must not spend its battery);
///   - a call the box answered without other lines: once more after 20 s — the box gives a phone that is still searching
///     two more lines then — and after that every searchFetchSec.
///
/// Monotonic seconds.
public struct SearchFetch: Equatable {
    public private(set) var nextAt: Double = 0
    public private(set) var failures = 0
    public private(set) var answers = 0
    private var beganAt: Double = 0

    /// the box's `widen_after`: a phone still searching this long after its first call is given more lines
    public static let repeatAfter: Double = 20
    /// the quick retries of an unanswered call last this long into a search
    public static let earlyFor: Double = 600
    /// a mark left by a search counts for this long
    public static let markFresh: Double = 60

    public init() {}

    /// Searching began: the first call is due now.
    public mutating func began(now: Double) {
        beganAt = now; failures = 0; answers = 0; nextAt = now
    }

    /// A call is being made: nothing else is due until it ends (`done`).
    public mutating func started(now: Double, policy: AutoPolicy) {
        nextAt = now + Double(policy.searchFetchSec)
    }

    /// A call ended. `answered`: the box answered it (lines, or its own refusal) — not: no way reached the box.
    public mutating func done(now: Double, answered: Bool, policy: AutoPolicy) {
        let every = Double(policy.searchFetchSec)
        if answered {
            failures = 0; answers += 1
            nextAt = now + (answers == 1 ? min(SearchFetch.repeatAfter, every) : every)
        } else {
            failures += 1
            let early = now - beganAt <= SearchFetch.earlyFor
            nextAt = now + (early ? min(every, failures == 1 ? 5 : failures == 2 ? 10 : 20) : every)
        }
    }

    public func due(now: Double) -> Bool { now >= nextAt }

    /// What a searching engine leaves in the store (at the search's start and at every step): when (wall seconds), and the
    /// labels it holds. Whichever fetch then brings other lines, the engine that starts on them knows which are new.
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
