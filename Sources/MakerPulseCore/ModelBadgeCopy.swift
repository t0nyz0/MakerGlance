import Foundation

/// Text for the two independent windows on a model growth badge.
public struct ModelBadgeCopy: Equatable, Sendable {
    public let total: String
    public let scopedTotal: String
    public let latest: String?
    public let compactLatest: String?
    public let accessibility: String

    public init(metric: Metric, delta: Int, period: String, fresh: LatestMetricIncrease?) {
        let units: String = switch metric {
        case .likes: absIfOne(delta) ? "like" : "likes"
        case .downloads: absIfOne(delta) ? "download" : "downloads"
        case .prints: absIfOne(delta) ? "print" : "prints"
        case .boosts: absIfOne(delta) ? "boost" : "boosts"
        case .collections: absIfOne(delta) ? "save" : "saves"
        case .followers: absIfOne(delta) ? "follower" : "followers"
        }
        let amount = delta > 0 ? "+\(delta.formatted())" : delta.formatted()
        total = "\(amount) \(units)"
        scopedTotal = period == ModelActivityWindow.today.title ? "\(total) today" : "\(total) · \(period)"
        if let fresh, fresh.delta > 0 {
            latest = "+\(fresh.delta.formatted()) since last check"
            compactLatest = "+\(fresh.delta.formatted()) last check"
            accessibility = "\(period): \(total). +\(fresh.delta.formatted()) since last comparable check."
        } else {
            latest = nil
            compactLatest = nil
            accessibility = "\(period): \(total)."
        }
    }
}

private func absIfOne(_ value: Int) -> Bool { value == 1 || value == -1 }
