import Foundation

/// Text for the two independent windows on a model growth badge.
public struct ModelBadgeCopy: Equatable, Sendable {
    public let total: String
    public let scopedTotal: String
    public let latest: String?
    public let compactLatest: String?
    public let latestOnly: String?
    public let accessibility: String

    public init(metric: Metric, delta: Int?, period: String, fresh: LatestMetricIncrease?) {
        total = delta.map { Self.amount($0, metric: metric) } ?? "\(metric.title) unavailable"
        scopedTotal = period == ModelActivityWindow.today.title ? "\(total) today" : "\(total) · \(period)"
        let summary = delta == nil ? "\(period) comparison unavailable." : "\(period): \(total)."
        if let fresh, fresh.delta > 0 {
            latest = "+\(fresh.delta.formatted()) since last check"
            compactLatest = "+\(fresh.delta.formatted()) last check"
            let increase = Self.amount(fresh.delta, metric: metric)
            latestOnly = (delta ?? 0) == 0 ? "\(increase) since last check" : nil
            let spoken = delta == nil ? increase : "+\(fresh.delta.formatted())"
            accessibility = "\(summary) \(spoken) since last comparable check."
        } else {
            latest = nil
            compactLatest = nil
            latestOnly = nil
            accessibility = summary
        }
    }

    private static func amount(_ value: Int, metric: Metric) -> String {
        let singular = value == 1 || value == -1
        let units: String = switch metric {
        case .likes: singular ? "like" : "likes"
        case .downloads: singular ? "download" : "downloads"
        case .prints: singular ? "print" : "prints"
        case .boosts: singular ? "boost" : "boosts"
        case .collections: singular ? "save" : "saves"
        case .followers: singular ? "follower" : "followers"
        }
        return "\(value > 0 ? "+" : "")\(value.formatted()) \(units)"
    }
}
