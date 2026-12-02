import Foundation

/// Our link: https://<the link address>/sub/<token>, a fragment allowed (it names the subscription). A link on
/// an earlier address is the same account and is moved to the current address, as the Android app does.
public enum EthaLink {
    /// The token of an https://<one of hosts>/sub/<token> link (≥ 8 characters, no slash), else nil.
    static func token(in text: String?, hosts: [String]) -> String? {
        guard let text = text else { return nil }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let c = URLComponents(string: t), c.scheme?.lowercased() == "https",
              let host = c.host?.lowercased(), hosts.contains(where: { $0.lowercased() == host }) else { return nil }
        let path = c.percentEncodedPath
        guard path.hasPrefix(Etha.subPath) else { return nil }
        let token = String(path.dropFirst(Etha.subPath.count))
        return token.count >= 8 && !token.contains("/") ? token : nil
    }

    /// A link on the current address.
    public static func isSubLink(_ text: String?) -> Bool { token(in: text, hosts: Etha.subHosts) != nil }

    /// The account token of a link on the current address.
    public static func token(of link: String?) -> String? { token(in: link, hosts: Etha.subHosts) }

    /// A link on an earlier address, or on the link hop inside Iran → the same token on the current one, the name
    /// after '#' kept. Anything else: nil.
    public static func migratedUrl(_ link: String?) -> String? {
        guard let link = link, let token = token(in: link, hosts: Etha.oldSubHosts + Etha.hopSubHosts) else { return nil }
        let t = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = t.firstIndex(of: "#").map { String(t[t.index(after: $0)...]) } ?? ""
        let next = "https://\(Etha.subHost)\(Etha.subPath)\(token)"
        return name.isEmpty ? next : next + "#" + name
    }

    /// The link as the app uses it: the current address as it is, an earlier one moved; anything else nil.
    public static func normalized(_ text: String?) -> String? {
        guard let text = text else { return nil }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSubLink(t) { return t }
        return migratedUrl(t)
    }

    /// Whether two links name the same account, whatever address or name either carries.
    public static func sameAccount(_ a: String?, _ b: String?) -> Bool {
        guard let ta = token(of: normalized(a)) else { return false }
        return ta == token(of: normalized(b))
    }

    // the direction and joining marks a right-to-left message leaves around a copied link or code: not spaces, never part of either
    private static let invisible = Set("\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{FEFF}".unicodeScalars)
    // what may stand around a code in a copied or forwarded message: quotes, brackets, a colon, the punctuation of a sentence
    private static let aroundCode: Set<Character> = ["`", "'", "\"", "«", "»", "(", ")", "[", "]", "<", ">", ":", ".", ",", "،", "؛"]
    private static let hexDigits = Set("0123456789abcdefABCDEF")

    /// 4.0.0 (the operator's word: no address in the chat): the bot hands out the token alone in place of a link. That
    /// token — 32 hexadecimal characters — as the link the app uses: https://<the link address>/sub/<it, in lower case>.
    /// Anything else: nil. The service makes every token that way; a shorter or longer run of characters is not one, so
    /// a word or a number that was copied is never taken for it. As the Android app does (EthaSubscription.linkOfCode).
    public static func link(ofCode text: String?) -> String? {
        guard let text = text else { return nil }
        var t = String(String.UnicodeScalarView(text.unicodeScalars.filter { !invisible.contains($0) })).trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = t.first, aroundCode.contains(first) { t.removeFirst() }
        while let last = t.last, aroundCode.contains(last) { t.removeLast() }
        guard t.count == 32, t.allSatisfy({ hexDigits.contains($0) }) else { return nil }
        return "https://\(Etha.subHost)\(Etha.subPath)\(t.lowercased())"
    }

    /// The link inside pasted text: tokens split on whitespace, trailing punctuation trimmed, an earlier address moved,
    /// and the token alone (link(ofCode:), 4.0.0) as its link. What is found first is taken.
    public static func extract(from text: String?) -> String? {
        guard let text = text else { return nil }
        let trailing: Set<Character> = [".", ",", ")", "]", "؛", "،"]
        for piece in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            var t = String(String.UnicodeScalarView(piece.unicodeScalars.filter { !invisible.contains($0) }))
            while let last = t.last, trailing.contains(last) { t.removeLast() }
            if let found = normalized(t) ?? link(ofCode: t) { return found }
        }
        return nil
    }

    /// The link without its fragment: the identity of a subscription and the URL that is fetched.
    public static func canonical(_ link: String) -> String {
        if let i = link.firstIndex(of: "#") { return String(link[..<i]) }
        return link
    }

    /// The fragment as the subscription's name, else the service's name.
    public static func name(of link: String) -> String {
        guard let i = link.firstIndex(of: "#") else { return Etha.subName }
        let frag = String(link[link.index(after: i)...]).removingPercentEncoding ?? ""
        let t = frag.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? Etha.subName : t
    }
}
