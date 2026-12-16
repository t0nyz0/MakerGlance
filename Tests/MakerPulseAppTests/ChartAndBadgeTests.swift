import SwiftUI
import XCTest
import MakerPulseCore
@testable import MakerPulse

@MainActor final class ChartAndBadgeTests: XCTestCase {
    func testRealModelCardsRenderWithAllPeriodsAndBothAppearances() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.sqlite")
        let storage = try Storage(url: url)
        var state = LibraryState()
        let design = Design(id: "7", title: "Fictional model", counts: Counts(likes: 27, downloads: 13))
        state.models = [design]
        let app = AppModel(isolatedStorage: storage, url: url, state: state,
                           api: MakerWorldAPI(transport: UIReplayTransport(state: state)))
        let sample = Sample(date: Date(), counts: Counts(likes: 10, downloads: 10))
        app.dailyBaselines = ["model:7": [.likes: sample, .downloads: sample]]
        try FreshPillAuditView.render(model: app, to: directory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }
        XCTAssertEqual(files.count, 10)
        for file in files { XCTAssertGreaterThan(try Data(contentsOf: file).count, 5000) }
    }

    func testModelHistoryHasItsOwnHeadingAndFiveModelMetrics() {
        let chart = HistoryMosaic.model(samples: [])
        XCTAssertEqual(chart.title, "Model history")
        XCTAssertEqual(chart.metrics, [.likes, .downloads, .prints, .boosts, .collections])
        XCTAssertEqual(HistoryMosaic(samples: []).title, "Profile history")
    }

    func testLargeHistoryPlotWithConstantAndNegativeValues() throws {
        let start = Date(timeIntervalSince1970: 1_786_000_000)
        let interval = DateInterval(start: start, duration: 4000 * 600)
        for flat in [true, false] {
            let values = (0..<4000).map { index in
                HistoryPoint(date: start.addingTimeInterval(Double(index) * 600), value: Decimal(flat ? 0 : index - 1000))
            }
            let view = MiniHistoryChart(title: "Sample", symbol: "heart", color: .blue, points: values,
                                        interval: interval, daily: false)
            XCTAssertTrue(view.bounds.contains(flat ? 0 : -1000))
            XCTAssertTrue(view.bounds.contains(flat ? 0 : 2999))
            let renderer = SwiftUI.ImageRenderer(content: view.frame(width: 380, height: 330))
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 380)
            XCTAssertEqual(image.height, 330)
        }
    }
}
