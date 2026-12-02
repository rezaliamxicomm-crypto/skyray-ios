import Foundation

/// 4.0.0 — what keeps a phone on its line. Pure; the same in both apps (the Android app's handler/AutoCalm); AutoCalmTests.
///
/// 3.1.1 made the stall alarm work, and the field showed what each alarm set off (two days, both apps, per 100 hours of
/// use): it fired some 140 times, on a line that then carried every byte 95–98 % of the times; each firing ran the
/// failover's short window, in which the line in use must answer by itself while any one of three backups is enough to
/// move — so phones that were awake left a healthy line far more often than before (the iPhone 30 times where it had left
/// one twice), and of the lines left and measured again within the hour five in six answered; each line left was held as
/// failed and reported as failed, the box took a line reported so twice out of the phone's set, and the tunnel reloaded on
/// the changed set at once. The customer felt that as connecting and disconnecting. Three rules end the chain:
///
///  - **leave fast, judge slow** — a failover still moves new connections within the short window, but the line left is
///    not held as failed and not reported as failed on that window's word. Once the line taken has answered and carried —
///    the phone's own network is then known to work — the line left is asked once more, alone, with the full window. Only
///    a line that stays silent then failed (`moveTrigger` "failover": the box counts it, one quiet fetch follows); one
///    that answers was a moment ("stall": nothing is held against it and the box counts nothing). A line whose own bytes
///    stopped in a pull needs no second question;
///  - **nothing answers is not yet "the lines failed"** — a search begins as before, but the line in use is held as
///    failed only when its bytes stopped, the screen says "searching" only once the search has lasted or the link has
///    answered and no line has (`shown`), and lines the box sends meanwhile are taken only when the link has answered and
///    no line of the set held does, or the search has gone on (`applyNow`);
///  - **other lines wait for a quiet moment** — a fetch that brings another set no longer reloads the tunnel while bytes
///    move through it (`applyNow`): the set held goes on working, and the engine watches its lines as it always did.
///    Another country, another account and another user id reload at once, as before: what is open must not stay where it
///    was opened, and an id the box has replaced is refused from that moment (LineReport.userIds).
///
/// Seconds here, as everywhere in this package (the Android object counts milliseconds).
public enum AutoCalm {
    /// No byte through the tunnel for this long: nothing the customer is doing would be held up by a reload.
    public static let quietApply: Double = 30

    /// A search this old takes the lines that wait, whether or not the link has answered since they came.
    public static let pendingInSearch: Double = 30

    /// A search is said on the screen once it has lasted this long (a lift, a tunnel on the road: the radio is back sooner).
    public static let searchShownAfter: Double = 10

    /// The report's trigger for new connections that moved out of a failover: "failover" when the line left failed its
    /// full window after the line taken had carried, "stall" when it answered — the box knows both words and counts a
    /// failure only under the first.
    public static func moveTrigger(oldLineFailed: Bool) -> String { oldLineFailed ? "failover" : "stall" }

    /// Other lines have come from the box while the tunnel runs on the ones it started with: reload on them now?
    /// `searchingFor`: how long the engine has been searching, nil when a line answers. `sinceTraffic`: how long ago a
    /// byte last moved through the tunnel, either way. `confirmedNone`: the link has just answered and no line of the set
    /// held did (the phone's own network is alive: it is the lines).
    public static func applyNow(searchingFor: Double?, sinceTraffic: Double, confirmedNone: Bool) -> Bool {
        if confirmedNone { return true }
        if let searching = searchingFor { return searching >= pendingInSearch }
        return sinceTraffic >= quietApply
    }

    /// Is a search said on the screen? `confirmed`: the link has answered in this search and no line did.
    public static func shown(searchingFor: Double, confirmed: Bool) -> Bool { confirmed || searchingFor >= searchShownAfter }
}
