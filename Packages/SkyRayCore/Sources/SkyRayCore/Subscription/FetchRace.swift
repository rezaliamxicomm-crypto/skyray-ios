import Foundation

/// The race of a fetch's ways (SubscriptionImporter.race), without the waiting — its rules, pure and tested.
///
/// The first way whose answer is the box's own word — a signed 200 or 403 — and fresh wins, **at once**: the decision is
/// handed out the moment that answer is taken, while the other ways run out on their own (the core's call cannot be cut
/// short) and their answers are dropped. Until 3.0.2 the fetch waited for every way to end before it returned — on a
/// network where ECH gets no answer and the hop answers in two seconds, the lines were stored twelve to twenty seconds
/// late (the independent audit of 3.1.0). Any other status (a 404, a 5xx: nothing signed) is kept aside and used only when
/// no way brings a signed answer, so a hop answering 404 fast cannot end the race. The replay rules (2.1): an answer signed
/// before the one this phone already holds is never taken; one older than Etha.signedMaxAge is never taken; one older than
/// Etha.signedStaleAfter is kept aside and the freshest of those taken only when nothing fresher comes. When every way
/// has ended without a winner the decision is the freshest stale answer, else the first other status, else nothing.
///
/// `take` may be called from any thread; the decision is handed out exactly once, outside the lock.
public final class FetchRace<W> {
    public enum Verdict: Equatable { case winner, stale, other, older, tooOld, nothing, late }

    private let lock = NSLock()
    private var left: Int
    private var over = false
    private var staleBest: (way: W, result: EchFetchResult)?
    private var other: (way: W, result: EchFetchResult)?
    private let held: Int64?
    private let now: Int64
    private let onDecision: ((way: W, result: EchFetchResult)?) -> Void

    /// `ways`: how many ways run (each ends with one `take`); with none the decision — nothing — is handed out here.
    public init(ways: Int, heldSignedAt: Int64?, now: Int64 = Int64(Date().timeIntervalSince1970), onDecision: @escaping ((way: W, result: EchFetchResult)?) -> Void) {
        self.left = ways; self.held = heldSignedAt; self.now = now; self.onDecision = onDecision
        if ways <= 0 { over = true; onDecision(nil) }
    }

    /// The race is decided: a way that has not started yet need not start.
    public var decided: Bool { lock.lock(); defer { lock.unlock() }; return over }

    /// A way ended. `answered` false (or no result): it reached nobody. → what was made of its answer.
    @discardableResult
    public func take(_ way: W, _ result: EchFetchResult?, answered: Bool) -> Verdict {
        var verdict = Verdict.nothing
        var decide = false
        var decision: (way: W, result: EchFetchResult)? = nil
        lock.lock()
        left -= 1
        if over {
            verdict = .late
        } else {
            if let r = result, answered {
                if !r.signedWord {
                    if other == nil { other = (way, r) }
                    verdict = .other
                } else if let h = held, r.signedAt > 0, r.signedAt < h {
                    verdict = .older
                } else if r.tooOld(now: now) {
                    verdict = .tooOld
                } else if r.stale(now: now) {
                    if staleBest == nil || r.signedAt > staleBest!.result.signedAt { staleBest = (way, r) }
                    verdict = .stale
                } else {
                    verdict = .winner
                    over = true; decide = true; decision = (way, r)
                }
            }
            if !over, left <= 0 {
                over = true; decide = true; decision = staleBest ?? other
            }
        }
        lock.unlock()
        if decide { onDecision(decision) }
        return verdict
    }
}
