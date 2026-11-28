import Foundation

/// Everything the app and the tunnel share, as JSON files in the App Group container (atomic writes).
/// Nothing else is stored anywhere: no analytics, no identifiers.
public final class SkyRayStore {
    public let root: URL
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970; e.outputFormatting = [.sortedKeys]; return e }()
    private let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }()

    public init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
    }

    /// The App Group container, or the caches directory when the group is missing (a misconfigured build).
    public static func appGroup() -> SkyRayStore {
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Etha.appGroup)
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return SkyRayStore(root: base.appendingPathComponent("skyray", isDirectory: true))
    }

    public var logsDir: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var appLogURL: URL { logsDir.appendingPathComponent("app.log") }
    public var tunnelLogURL: URL { logsDir.appendingPathComponent("tunnel.log") }
    public var xrayLogURL: URL { logsDir.appendingPathComponent("xray.log") }

    private func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    private func read<T: Decodable>(_ name: String, as type: T.Type) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        return try? decoder.decode(type, from: data)
    }
    private func write<T: Encodable>(_ value: T, _ name: String) {
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url(name), options: .atomic)
    }
    private func remove(_ name: String) { try? FileManager.default.removeItem(at: url(name)) }

    // MARK: the subscription
    public func loadSnapshot() -> SubscriptionSnapshot? { read("snapshot.json", as: SubscriptionSnapshot.self) }
    /// The stored subscription's file: the tunnel looks at when it last changed (3.1.0), not at a flag another process may have lost.
    public var snapshotURL: URL { url("snapshot.json") }
    public func saveSnapshot(_ s: SubscriptionSnapshot) { write(s, "snapshot.json") }

    public var selection: Selection {
        get { read("selection.json", as: Selection.self) ?? Selection() }
        set { write(newValue, "selection.json") }
    }
    public func updateSelection(_ change: (inout Selection) -> Void) { var s = selection; change(&s); selection = s }

    public var tunnelState: TunnelState {
        get { read("tunnel-state.json", as: TunnelState.self) ?? TunnelState() }
        set { write(newValue, "tunnel-state.json") }
    }
    public func updateTunnelState(_ change: (inout TunnelState) -> Void) { var s = tunnelState; change(&s); tunnelState = s }

    // MARK: small flags
    private struct Flags: Codable { var deletedLink: String?; var exitWant: String?; var exitMs: [String: Int64]?; var declarationAccepted: Bool?; var lastRefreshAttempt: Date?; var oldAppImportTried: Bool?; var rate: RatePrompt?; var fetchWays: [String: String]?; var linesFingerprint: String?; var linesChanged: Bool?; var exitMoved: Bool?; var lastSignedAt: Int64?; var deviceCode: String? }
    private var flags: Flags { get { read("flags.json", as: Flags.self) ?? Flags() } set { write(newValue, "flags.json") } }
    public var deletedLink: String? { get { flags.deletedLink } set { var f = flags; f.deletedLink = newValue; flags = f } }
    public var declarationAccepted: Bool { get { flags.declarationAccepted ?? false } set { var f = flags; f.declarationAccepted = newValue; flags = f } }
    public var lastRefreshAttempt: Date? { get { flags.lastRefreshAttempt } set { var f = flags; f.lastRefreshAttempt = newValue; flags = f } }
    /// The previous SkyRay's files were looked at once for the customer's link (OldAppFiles).
    public var oldAppImportTried: Bool { get { flags.oldAppImportTried ?? false } set { var f = flags; f.oldAppImportTried = newValue; flags = f } }
    /// The rating ask's counters (RatePrompt): the phone's, not the account's — "Delete account" leaves them.
    public var ratePrompt: RatePrompt { get { flags.rate ?? RatePrompt() } set { var f = flags; f.rate = newValue; flags = f } }

    /// Which fetch way answered first on a network ("ech" / "tunnel" / "hop"), by its signature (SubscriptionImporter).
    public func fetchWay(on network: String) -> String? { flags.fetchWays?[network] }
    public func rememberFetchWay(_ way: String, on network: String) { var f = flags; var w = f.fetchWays ?? [:]; w[network] = way; f.fetchWays = w; flags = f }
    /// The fingerprint of the stored lines (LineReport.fingerprint) and whether the last fetch changed it (the running tunnel must reload).
    public var linesFingerprint: String? { get { flags.linesFingerprint } set { var f = flags; f.linesFingerprint = newValue; flags = f } }
    public var linesChanged: Bool { get { flags.linesChanged ?? false } set { var f = flags; f.linesChanged = newValue; flags = f } }
    /// The last fetch brought another country than the stored one (3.0.2): the running tunnel must drop what is open, not only reload.
    public var exitMoved: Bool { get { flags.exitMoved ?? false } set { var f = flags; f.exitMoved = newValue; flags = f } }
    /// The signed time of the last subscription answer taken (SubscriptionImporter: an older one is never taken again).
    public var lastSignedAt: Int64? { get { flags.lastSignedAt } set { var f = flags; f.lastSignedAt = newValue; flags = f } }
    /// This phone's code for the box, as the app last made it (3.1.0): the tunnel sends it on the fetches it makes by itself —
    /// it cannot read the app's Keychain, and a fetch without the code would be answered as a phone the box does not know.
    public var deviceCode: String? { get { flags.deviceCode } set { var f = flags; f.deviceCode = newValue; flags = f } }
    /// The Servers box (3.0.0): a choice the box has not confirmed yet ("auto" for none), and the countries' last measured latencies.
    public var exitWant: String? { get { flags.exitWant } set { var f = flags; f.exitWant = newValue; flags = f } }
    public var exitMeasured: [String: Int64] { get { flags.exitMs ?? [:] } set { var f = flags; f.exitMs = newValue; flags = f } }

    // MARK: Auto's memory of the lines, per network (LineHealth; the extension writes it, "Delete account" removes it)
    private var lineHealthAll: [String: LineHealth] { read("line-health.json", as: [String: LineHealth].self) ?? [:] }
    public func lineHealth(on network: String) -> LineHealth { lineHealthAll[network] ?? LineHealth() }
    public func saveLineHealth(_ health: LineHealth, on network: String) { var all = lineHealthAll; all[network] = health; write(all, "line-health.json") }

    /// "Delete account": the subscription, the selection and the tunnel state go; the deleted link is
    /// remembered so the clipboard import never puts it straight back; the declaration stays accepted.
    public func wipe(rememberingDeletedLink link: String?) {
        remove("snapshot.json"); remove("selection.json"); remove("tunnel-state.json"); remove("line-health.json")
        for name in ["app.log", "tunnel.log", "xray.log"] { try? FileManager.default.removeItem(at: logsDir.appendingPathComponent(name)) }
        var f = flags; f.deletedLink = link; f.lastRefreshAttempt = nil; f.linesFingerprint = nil; f.linesChanged = nil; f.exitMoved = nil; f.lastSignedAt = nil; f.exitWant = nil; f.exitMs = nil; flags = f
    }
}
