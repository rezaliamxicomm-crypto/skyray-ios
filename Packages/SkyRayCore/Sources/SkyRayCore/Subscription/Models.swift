import Foundation

/// What the subscription headers say. -1 = the header was never seen; total 0 = unlimited; expire 0 = never.
public struct SubscriptionInfo: Codable, Equatable {
    public var upload: Int64 = -1
    public var download: Int64 = -1
    public var total: Int64 = -1
    public var expire: Int64 = -1
    public var profileTitle: String?
    public var announce: String?
    public var supportURL: String?
    public var webPageURL: String?
    public var updateIntervalMinutes: Int64?
    public var linkHops: String?           // the service's last X-Etha-Link-Hops ("host=ip,…"): where the link hop inside Iran is
    public var autoPolicy: String?         // the service's last X-Etha-Auto: Auto's numbers over AutoPolicy's defaults
    public var hint: String?               // the service's last X-Etha-Hint: the box's ranking of the lines on this network (Hint), advice for Auto
    public var signedAt: Int64?            // X-Etha-Sig-At of the last answer: the time the box signed it (the replay rule)
    public var exits: String?              // the service's last X-Etha-Exits: the countries on offer (Exits, the Servers box, 3.0.0)
    public var exit: String?               // the service's last X-Etha-Exit: the box's word of this phone's choice ("" = Auto)
    public var appMin: String?             // the service's last X-Etha-App-Min: the lowest app version per platform (the update screen)
    public var appLatest: String?          // the service's last X-Etha-App-Latest (3.1.0): the newest version each store carries (the Update button)
    public var infoUpdated: Date?
    public init() {}
}

/// One server line of the subscription with its Xray outbound (built once, in the app process).
public struct Line: Codable, Identifiable, Equatable {
    public let id: String
    public let link: String
    public let remark: String
    public let transport: String?
    public let endpointLabel: String?
    public let port: Int?
    public let order: Int
    public let outboundJSON: String
    public init(id: String, link: String, remark: String, transport: String?, endpointLabel: String?, port: Int?, order: Int, outboundJSON: String) {
        self.id = id; self.link = link; self.remark = remark; self.transport = transport
        self.endpointLabel = endpointLabel; self.port = port; self.order = order; self.outboundJSON = outboundJSON
    }
    public var displayName: String { LineName.display(remark) }
}

public struct SubscriptionSnapshot: Codable, Equatable {
    public var url: String
    public var name: String
    public var fetchedAt: Date
    public var info: SubscriptionInfo
    public var lines: [Line]
    public init(url: String, name: String, fetchedAt: Date, info: SubscriptionInfo, lines: [Line]) {
        self.url = url; self.name = name; self.fetchedAt = fetchedAt; self.info = info; self.lines = lines
    }
}

/// The customer's choice and the last measurements. results: line id → ms (> 0), -1 failed, absent = untested.
public struct Selection: Codable, Equatable {
    public var selectedLineId: String?
    public var pinned: Bool = false
    public var lastTestAt: Date?
    public var results: [String: Int64] = [:]
    public init() {}

    public func delay(of id: String) -> Int64 { results[id] ?? 0 }
    public func candidates(_ lines: [Line]) -> [AutoSelect.Candidate] {
        lines.map { AutoSelect.Candidate(id: $0.id, delayMs: delay(of: $0.id), order: $0.order) }
    }
}

/// What the tunnel extension last reported, mirrored into the App Group for the app. results: the extension's own
/// measurements of the lines through the running core (line id → ms, -1 failed), lastRoundAt when they were made.
public struct TunnelState: Codable, Equatable {
    public var activeLineId: String?
    public var results: [String: Int64]?
    public var lastRoundAt: Date?
    public var lastProbeMs: Int64?
    public var lastProbeAt: Date?
    public var switchedTo: String?
    public var switchedAt: Date?
    public var footprintMB: Double?
    public var xrayVersion: String?
    public var startedAt: Date?
    public var searching: Bool?           // no line answers (2.0.0)
    public var searchSaid: Bool?          // 4.0.0: …and the screen is to say so — once the search has lasted or the link has answered and no line did (AutoCalm.shown); `searching` itself is at once, and the app's own fetches follow it
    public var latencyMs: Int64?          // the line in use's last time, -1 failed
    public var latencyAt: Date?
    public var lineReport: String?        // what Auto measured last (LineReport), for the next fetch; cleared once sent
    public var outage: Bool?              // the box says every phone of this network fails on every line (the hint's out=1): "it is not you"
    public var failoverAt: Date?          // Auto last left a dead line then (the app's quiet fetch follows)
    public var expired: Bool?             // the box said the subscription ended (a signed 403 on a fetch, 2.1.2): Auto looks for nothing until a fetch answers again
    public var searchMark: String?        // 3.1.0: left by a searching engine (SearchFetch.mark: when, and the labels it holds) — the engine that starts on other lines measures the new ones first
    public var peakMB: Double?            // 3.1.0: the tunnel's largest memory footprint since it started
    public var tunnelFetches: Int?        // 3.1.0: the fetches the tunnel made by itself since it started…
    public var fetchSkips: Int?           // …and the ones it did not make because its memory was too near the limit
    public init() {}
}
