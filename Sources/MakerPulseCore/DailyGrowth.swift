import Foundation

public enum DailyBaselineIndex {
    /// Use the same full-resolution samples as the activity and performance
    /// windows. Sparse responses can establish each metric at a different time.
    public static func build(profile: [Sample], models: [String: [Sample]], now: Date = Date(),
                             calendar: Calendar = .autoupdatingCurrent) -> [String: [Metric: Sample]] {
        let start = calendar.startOfDay(for: now)
        let metrics = Metric.allCases
        func earliest(_ samples: [Sample]) -> [Metric: Sample] {
            var result: [Metric: Sample] = [:]
            for sample in samples where sample.date >= start && sample.date <= now {
                for metric in metrics where sample.counts[metric] != nil {
                    if let previous = result[metric], previous.date <= sample.date { continue }
                    result[metric] = sample
                }
            }
            return result
        }
        var index = ["profile": earliest(profile)]
        for (id, samples) in models { index["model:\(id)"] = earliest(samples) }
        return index
    }
}

public struct DayGrowth: Sendable, Equatable {
    public var value: Int?
    public var baselineDate: Date?
    public var interval: DateInterval
    public var timeZoneID: String
    public var isPartial: Bool { baselineDate.map { $0.timeIntervalSince(interval.start) >= 1 } ?? true }
    public static func evaluate(metric: Metric, baseline: Sample?, current: Counts, now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> DayGrowth {
        let day = calendar.dateInterval(of: .day, for: now)!
        guard let baseline, baseline.date >= day.start, baseline.date < day.end, baseline.date <= now,
            let before = baseline.counts[metric], let latest = current[metric] else {
            return DayGrowth(value: nil, baselineDate: nil, interval: day, timeZoneID: calendar.timeZone.identifier)
        }
        return DayGrowth(value: latest - before, baselineDate: baseline.date, interval: day, timeZoneID: calendar.timeZone.identifier)
    }
}
