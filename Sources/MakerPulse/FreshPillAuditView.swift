import AppKit
import SwiftUI
import MakerPulseCore

// Synthetic visual fixture; it cannot read or replace the account library.
struct FreshPillAuditView: View {
    static let now = Date(timeIntervalSince1970: 1_786_000_000)
    static func check(_ delta: Int) -> LatestMetricIncrease {
        LatestMetricIncrease(delta: delta, checkedAt: now, previousCheckAt: now.addingTimeInterval(-900))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Shared model growth badge").appFont(.headline)
            Text("Today, alternate periods, unchanged results, and narrow cards.").appFont(.callout).foregroundStyle(Palette.secondaryText)
            ModelGrowthBadge(metric: .likes, delta: 17, fresh: Self.check(4))
            ModelGrowthBadge(metric: .likes, delta: 37, fresh: Self.check(4), period: ModelActivityWindow.day.title)
            ModelGrowthBadge(metric: .collections, delta: 146, fresh: Self.check(8), period: ModelActivityWindow.week.title)
            ModelGrowthBadge(metric: .boosts, delta: 1)
            ModelGrowthBadge(metric: .prints, delta: 8, fresh: Self.check(1))
            ModelGrowthBadge(metric: .downloads, delta: 1002, fresh: Self.check(12), period: ModelActivityWindow.week.title)
                .frame(width: 155, alignment: .leading)
                .environment(\.appTextScale, 1.25)
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Palette.canvas)
    }

    @MainActor static func render(model: AppModel, to output: URL) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func render<V: View>(_ view: V, name: String, width: CGFloat, height: CGFloat, scheme: ColorScheme) throws {
            let renderer = SwiftUI.ImageRenderer(content: view.environmentObject(model)
                .environment(\.colorScheme, scheme)
                .frame(width: width, height: height, alignment: .topLeading).background(Palette.canvas))
            renderer.scale = 2
            guard let image = renderer.cgImage else { throw PulseError.incomplete("offscreen badge render") }
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw PulseError.incomplete("offscreen badge image encoding")
            }
            try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
        }

        guard let modelFixture = model.state.models.first(where: { design in
            (model.dayGrowth(for: design, metric: .likes).value ?? 0) > 0
        }) else { throw PulseError.incomplete("synthetic Models growth fixture") }
        model.latestModelIncreases[modelFixture.id] = [.likes: check(4), .downloads: check(2)]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let history = [
            Sample(date: now.addingTimeInterval(-1800), counts: Counts(likes: 10, downloads: 10, boosts: 10, collections: 10)),
            Sample(date: now, counts: Counts(likes: 27, downloads: 13, boosts: 11, collections: 58))
        ]
        guard let fixture = ModelActivity.ranked(designs: [modelFixture], samples: [modelFixture.id: history], events: [],
                                                  window: .today, now: now, calendar: calendar).first,
              fixture.deltas[.likes] == 17 else { throw PulseError.incomplete("synthetic Dashboard growth fixture") }
        for scheme: ColorScheme in [.light, .dark] {
            let label = scheme == .dark ? "dark" : "light"
            try render(Self(), name: "badge-states-" + label, width: 440, height: 415, scheme: scheme)
            try render(ModelCard(design: modelFixture), name: "models-" + label, width: 285, height: 490, scheme: scheme)
            for period in ModelActivityWindow.allCases {
                try render(DashboardModelRow(item: fixture, window: period), name: "dashboard-\(period.rawValue)-" + label,
                           width: 285, height: 490, scheme: scheme)
            }
        }
        try Data("Rendered 10 synthetic, offscreen SwiftUI fixtures.\n".utf8)
            .write(to: output.appendingPathComponent("success.txt"), options: .atomic)
    }
}
