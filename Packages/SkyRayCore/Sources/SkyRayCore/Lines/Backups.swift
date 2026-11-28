import Foundation

/// The failover's backups (3.1.0) — pure, the same in both apps (the Android app's handler/Backups). When the line in use
/// stalls it is tested together with up to three other lines at once (until 3.0.2: with one, then one more). A filter that
/// takes a block of addresses takes every line in it, so two lines of one block are one bet: the three are taken from
/// ranges the line in use is not in and that differ from each other, as far as the phone holds such lines; and one of them
/// is of the other kind (a Cloudflare line beside relay lines, or the reverse) when the phone holds one, because a network
/// can also drop a whole kind.
public enum Backups {
    /// One line: its id, its server address, its label (LineReport.label).
    public struct Line: Equatable {
        public let id: String
        public let server: String?
        public let label: String?
        public init(id: String, server: String?, label: String?) { self.id = id; self.server = server; self.label = label }
    }

    /// The server address of a share link (`vless://<id>@<host>:<port>?…`): the host between the last `@` before the query and
    /// the port, an IPv6 address without its brackets; nil when the link has none.
    public static func server(ofLink link: String) -> String? {
        guard let scheme = link.range(of: "://") else { return nil }
        var rest = link[scheme.upperBound...]
        if let end = rest.firstIndex(where: { $0 == "?" || $0 == "#" || $0 == "/" }) { rest = rest[..<end] }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        var host = String(rest)
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        return host.isEmpty ? nil : host
    }

    /// relay (Reality through a relay) or cf (a line through Cloudflare); "" when the line is not one of ours.
    public static func kind(_ line: Line) -> String {
        let l = line.label ?? ""
        if l.hasPrefix("REALITY-") { return "relay" }
        if l.hasPrefix("WS-") || l.hasPrefix("XHTTP-") { return "cf" }
        return ""
    }

    /// The line's range: an IPv4 address's /24, an IPv6 address's /64, a name as it is; prefixed with its kind, so a
    /// Cloudflare address and a relay address are never one range.
    public static func range(_ line: Line) -> String {
        let s = (line.server ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let v4 = s.split(separator: ".", omittingEmptySubsequences: false)
        let net: String
        if v4.count == 4, v4.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) {
            net = v4.prefix(3).joined(separator: ".")
        } else if s.contains(":") {
            net = s.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ":", omittingEmptySubsequences: false).prefix(4).joined(separator: ":")
        } else {
            net = s
        }
        return kind(line) + "/" + net
    }

    /// Up to `count` ids for `current`. `preferred`: the other lines worth trying, best first; `fill`: the ones held as
    /// failed or called dead by the box, taken only when the preferred do not make the count. First the preferred whose
    /// range is not taken yet (the line in use's is taken), then the rest of the preferred in their order, then the fill
    /// (again a new range first). Then, when every one picked is of the line in use's kind and a preferred line of
    /// another kind is at hand, it takes the last place.
    public static func pick(current: Line, preferred: [Line], count: Int = 3, fill: [Line] = []) -> [String] {
        if count <= 0 { return [] }
        var pref: [Line] = []
        for l in preferred where l.id != current.id && !pref.contains(where: { $0.id == l.id }) { pref.append(l) }
        var rest: [Line] = []
        for l in fill where l.id != current.id && !pref.contains(where: { $0.id == l.id }) && !rest.contains(where: { $0.id == l.id }) { rest.append(l) }
        var taken: Set<String> = [range(current)]
        var picked: [Line] = []
        for group in [pref, rest] {
            for l in group {
                if picked.count >= count { break }
                if !picked.contains(where: { $0.id == l.id }), taken.insert(range(l)).inserted { picked.append(l) }
            }
            for l in group {
                if picked.count >= count { break }
                if !picked.contains(where: { $0.id == l.id }) { picked.append(l) }
            }
        }
        let mine = kind(current)
        if !picked.isEmpty, picked.allSatisfy({ kind($0) == mine }),
           let other = pref.first(where: { l in kind(l) != mine && !picked.contains(where: { $0.id == l.id }) }) {
            if picked.count >= count { picked[picked.count - 1] = other } else { picked.append(other) }
        }
        return picked.map { $0.id }
    }
}
