import Foundation

/// What Auto measured, for the box: the header X-Etha-Lines on the next subscription fetch (the API stores it as one
/// row of line_reports; the panel shows it — the customer sees no line name). The same shape as the Android app's
/// EthaReport:
///
///     v=1;t=<epoch s>;trig=<connect|first|auto|failover|manual|network|search>;use=<label>;sw=<0|1>;r=<kbps>;l=<label>:<ms>,<label>:-1,…;c=<label>:<ms>,…;p=<label>:<got>/<want>/<ms>/<why>/<end>,…
///
/// `r` (2.1): the best five-second download rate seen on the line in use during the pass, in kbps, when any (the passive
/// throughput figure for the box's ranking; a latency probe cannot see a slow line). `c` (2.1.1): the connect time of each
/// line that was measured — its first request, handshakes and all — beside `l`'s warm round trip; only lines with one. `p` (2.1.2):
/// the pulls since the last report — `want` KB of the box's blob asked through the line, `got` the KB that came, `ms` how long it took
/// or ran, `why` c (at Connect) | s (a stall whose HEAD passed) | w (before a switch) | h (the box called the line dead), `end` how
/// it ended — f every byte came, i the bytes stopped (no byte for the stall window: the line answers but carries nothing), w the
/// window ran out with bytes still coming (slow, but carrying), e no answer at all; at most maxPulls, the newest kept.
///
/// A label is the line's name without its "EthaVPN-" prefix (REALITY-relay-FRA9-443, XHTTP-api-CleanIP1-443); a line
/// named otherwise is left out. ms -1 = no answer. The header stays under 4 KB (at most 64 lines).
public enum LineReport {
    public static let prefix = "EthaVPN-"
    public static let maxLines = 64
    public static let maxPulls = 16
    private static let label = try! NSRegularExpression(pattern: "^[A-Za-z0-9._-]{1,48}$")

    /// One pull (2.1.2): the line's label, the KB that came, the KB asked, the time, why, how it ended (f | i | w | e; "" = f when every
    /// byte came, else i).
    public struct Pull: Equatable {
        public let label: String
        public let got: Int
        public let want: Int
        public let ms: Int64
        public let why: String
        public let end: String
        public init(label: String, got: Int, want: Int, ms: Int64, why: String, end: String = "") {
            self.label = label; self.got = got; self.want = want; self.ms = ms; self.why = why; self.end = end
        }
        public var endLetter: String { end.isEmpty ? (got >= want ? "f" : "i") : String(end.prefix(1)) }
        /// The line carries: every byte came, or the window ran out with bytes still coming.
        public var carries: Bool { endLetter == "f" || (endLetter == "w" && got > 0) }
    }

    /// Pure: a bare label (without the prefix) of the shape the box takes.
    static func isLabel(_ l: String) -> Bool {
        label.firstMatch(in: l, range: NSRange(location: 0, length: (l as NSString).length)) != nil
    }

    /// The line's label for the box, or nil when the line is not one of ours.
    public static func label(_ remark: String?) -> String? {
        guard let r = remark?.trimmingCharacters(in: .whitespaces), r.hasPrefix(prefix) else { return nil }
        let l = String(r.dropFirst(prefix.count))
        let range = NSRange(location: 0, length: (l as NSString).length)
        return label.firstMatch(in: l, range: range) != nil ? l : nil
    }

    /// The header. `results`: (remark, ms) in the subscription's order, -1 failed, 0 not measured (left out); nil when
    /// nothing measured was one of our lines.
    public static func build(now: Date, trigger: String, inUseRemark: String?, switched: Bool, results: [(String, Int64)], rateKbps: Int64 = 0,
                             colds: [String: Int64] = [:], pulls: [Pull] = []) -> String? {
        var items: [String] = []
        var named = Set<String>()
        for (remark, ms) in results {
            guard let l = label(remark), ms != 0 else { continue }
            items.append("\(l):\(ms < 0 ? -1 : ms)"); named.insert(l)
            if items.count == maxLines { break }
        }
        if items.isEmpty { return nil }
        var cold: [String] = []
        for (remark, _) in results {
            guard let l = label(remark), named.contains(l), let c = colds[remark], c > 0 else { continue }
            cold.append("\(l):\(c)")
        }
        let use = label(inUseRemark) ?? ""
        let rate = rateKbps > 0 ? ";r=\(rateKbps)" : ""
        let c = cold.isEmpty ? "" : ";c=\(cold.joined(separator: ","))"
        let valid = pulls.filter { isLabel($0.label) && $0.want > 0 }.suffix(maxPulls)
        let p = valid.isEmpty ? "" : ";p=" + valid.map { "\($0.label):\(max(0, $0.got))/\($0.want)/\(max(0, $0.ms))/\($0.why.isEmpty ? "o" : String($0.why.prefix(1)))/\($0.endLetter)" }.joined(separator: ",")
        return "v=1;t=\(Int64(now.timeIntervalSince1970));trig=\(trigger);use=\(use);sw=\(switched ? 1 : 0)\(rate);l=\(items.joined(separator: ","))\(c)\(p)"
    }

    /// The report as the fetch sends it (3.0.2): with whether the VPN is up at that moment — `;on=1` or `;on=0`. A report is the
    /// tunnel's last word and rides on every fetch until a new one, also after the VPN was switched off: without this the box cannot
    /// tell a phone that is cut from one that was put away. The box ignores a key it does not know. Empty stays empty.
    public static func withVpn(_ report: String, vpnUp: Bool) -> String { report.isEmpty ? "" : report + ";on=" + (vpnUp ? "1" : "0") }

    /// The report with what 4.0.2's two rules did since the tunnel's engine started — `;k=<asked>/<stayed>/<answering>/<since>`:
    /// failed tests of the line in use asked again because bytes were coming back through the tunnel; of them the times the
    /// line answered and stayed; sweeps in which the line in use answered and stayed although another line had answered
    /// sooner; and the second (epoch) that engine started. TOTALS since then, in every report: the box takes the last it holds
    /// of each start, so a report carried twice (a fetch that is not ours to clear leaves the header standing) or never
    /// miscounts nothing. Moves that never happened leave no other trace: without this the box could not tell whether the
    /// rules do anything. Nothing done: nothing added. The box ignores a key it does not know. Empty stays empty.
    public static func withCalm(_ report: String, k: [Int], since: Int64) -> String {
        if report.isEmpty || since <= 0 || !k.contains(where: { $0 > 0 }) { return report }
        return report + ";k=" + k.map { String(min(max($0, 0), 9999)) }.joined(separator: "/") + "/" + String(min(since, 9_999_999_999))
    }

    /// The report as it is kept (3.1.1): with what the phone itself was like WHEN IT WAS MADE — `net` 0 when the phone's own
    /// network was gone (the tunnel's path monitor), `pw` 1 in Low Power Mode. A report in which no line answers read the same
    /// for a phone whose lines had died and one in a lift: the box could not tell them apart, and the day's count of cut phones
    /// held both. Nothing is decided on these in the app; the box ignores a key it does not know. (Android adds `scr`, the
    /// screen: an extension cannot see it.) Empty stays empty.
    public static func withPhone(_ report: String, net: Bool, lowPower: Bool) -> String {
        report.isEmpty ? "" : report + ";net=" + (net ? "1" : "0") + ";pw=" + (lowPower ? "1" : "0")
    }

    /// A kept report told that the phone's own network has gone since it was made: `net=1` becomes `net=0`; a report that says
    /// nothing of the network gets the key. A search begins seconds before the system gives a network up, and its report would
    /// otherwise ride the next fetch saying "a network". Empty stays empty.
    public static func netGone(_ report: String) -> String {
        if report.isEmpty { return "" }
        var parts = report.components(separatedBy: ";")
        if parts.contains("net=0") { return report }
        if let i = parts.firstIndex(of: "net=1") { parts[i] = "net=0"; return parts.joined(separator: ";") }
        return report + ";net=0"
    }

    /// One text for a set of lines: the same set → the same text, whatever their ids (the line's link without its name)
    /// and whatever Cloudflare's ECH configuration of the hour — the `ech=` value and the `echConfigList` inside an XHTTP
    /// line's `extra=` (its download leg) are left out, or every refresh after Cloudflare rotates it (about hourly)
    /// would count as new lines and restart the running core; a stale configuration is refreshed at the next Connect.
    public static func fingerprint(_ lines: [Line]) -> String {
        lines.map { line -> String in
            let link = line.link
            let bare = link.firstIndex(of: "#").map { String(link[..<$0]) } ?? link
            return stableLink(bare) + "#" + line.remark
        }.sorted().joined(separator: "|")
    }

    /// The user ids a fingerprint holds (each line's `scheme://<id>@host`). 4.0.0: other addresses under the same id wait
    /// for a quiet moment (AutoCalm), but another id is another identity at the box — the id the running tunnel dials with
    /// may be refused from that moment (the box's "new user ID", a phone given a new id) — so that change reloads the
    /// tunnel at once. A line whose link names no id (not one of ours) adds none.
    public static func userIds(_ fingerprint: String) -> Set<String> {
        var ids = Set<String>()
        for part in fingerprint.split(separator: "|") {
            guard let scheme = part.range(of: "://") else { continue }
            let authority = part[scheme.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            guard let at = authority.lastIndex(of: "@") else { continue }
            let id = authority[..<at]
            if !id.isEmpty { ids.insert(String(id)) }
        }
        return ids
    }

    /// The link's query without its volatile parts: `ech=` dropped, `extra=` re-encoded with sorted keys and without
    /// `downloadSettings.tlsSettings.echConfigList`; anything unparseable is kept as it is.
    static func stableLink(_ link: String) -> String {
        guard let q = link.firstIndex(of: "?") else { return link }
        let base = String(link[..<q])
        let params = link[link.index(after: q)...].split(separator: "&", omittingEmptySubsequences: true).map(String.init)
        var kept: [String] = []
        for param in params {
            let key = param.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? param
            if key.lowercased() == "ech" { continue }
            if key.lowercased() == "extra", let eq = param.firstIndex(of: "=") {
                kept.append("extra=" + stableExtra(String(param[param.index(after: eq)...])))
                continue
            }
            kept.append(param)
        }
        return kept.isEmpty ? base : base + "?" + kept.joined(separator: "&")
    }

    /// The tunnel's memory for the operator (3.1.0, the header X-Etha-Mem): `now=23.4;peak=31.0;tf=2;sk=0` — its footprint
    /// in MiB now and at its highest since it started, the fetches it made by itself, the ones it skipped because the
    /// footprint was too near the system's limit for an extension. nil when the tunnel has measured nothing yet.
    public static func memory(now: Double?, peak: Double?, fetches: Int?, skips: Int?) -> String? {
        guard let now = now, now > 0 else { return nil }
        let top = max(peak ?? now, now)
        return String(format: "now=%.1f;peak=%.1f;tf=%ld;sk=%ld", locale: Locale(identifier: "en_US_POSIX"), now, top, max(0, fetches ?? 0), max(0, skips ?? 0))
    }

    private static func stableExtra(_ encoded: String) -> String {
        guard let json = encoded.removingPercentEncoding, let data = json.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return encoded }
        if var download = object["downloadSettings"] as? [String: Any] {
            if var tls = download["tlsSettings"] as? [String: Any] {
                tls.removeValue(forKey: "echConfigList")
                download["tlsSettings"] = tls
            }
            object["downloadSettings"] = download
        }
        guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: out, encoding: .utf8) else { return encoded }
        return text
    }
}
