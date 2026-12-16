import AppKit
import Combine
import MakerPulseCore

@MainActor enum ImageRenderer {
    static func load(_ url: URL, fallback: URL? = nil, pixelWidth: Int = 480, reloadID: Int = ImageRefresh.shared.reloadID) async -> NSImage? {
        guard let image = await ThumbnailPipeline.shared.load(url, fallback: fallback, pixelWidth: pixelWidth, reloadID: reloadID),
              !Task.isCancelled else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}

@MainActor final class ImageRefresh: ObservableObject {
    static let shared = ImageRefresh()
    @Published private(set) var revision = 0
    private(set) var reloadID = 0
    func retry() { revision += 1 }
    func reload() { reloadID += 1; retry() }
}
