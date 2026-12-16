import CoreGraphics
import Foundation
import ImageIO
import OSLog

/// Coalesce transfers by URL, including signed originals shared between a
/// print card and its detail sheet. Keep decoded sizes separate.
public actor ThumbnailPipeline {
    public static let shared = ThumbnailPipeline(fetch: ThumbnailTransport().fetch)

    typealias Fetch = @Sendable (URLRequest) async -> Result<Data, ThumbnailFailure>
    private let fetch: Fetch
    private let retryDelay: Duration
    private let encoded = NSCache<NSURL, NSData>()
    private let decoded = NSCache<NSString, CGImage>()
    private let failures = NSCache<NSURL, FailureRecord>()
    private let revalidated = NSCache<NSURL, NSNumber>()
    private var inFlight: [URL: Task<Result<Data, ThumbnailFailure>, Never>] = [:]
    private var generation = 0

    private final class FailureRecord {
        let reason: ThumbnailFailure
        let until: Date
        init(_ reason: ThumbnailFailure) {
            self.reason = reason
            until = Date().addingTimeInterval(reason == .transient ? 30 : 3600)
        }
    }

    init(retryDelay: Duration = .seconds(2), fetch: @escaping Fetch) {
        self.fetch = fetch
        self.retryDelay = retryDelay
        encoded.totalCostLimit = 12 * 1024 * 1024
        encoded.countLimit = 300
        decoded.totalCostLimit = 40 * 1024 * 1024
        decoded.countLimit = 220
        failures.countLimit = 500
        revalidated.countLimit = 1000
    }

    public func load(_ url: URL, fallback: URL? = nil, pixelWidth: Int = 480, reloadID: Int = 0) async -> CGImage? {
        guard !Task.isCancelled, reloadID >= generation, ImageURLPolicy.original(url.absoluteString) != nil else { return nil }
        if reloadID > generation {
            // A Settings reload also applies to images offscreen at the time.
            // Never let an earlier request repopulate the new generation.
            generation = reloadID
            encoded.removeAllObjects()
            decoded.removeAllObjects()
            failures.removeAllObjects()
            for task in inFlight.values { task.cancel() }
            inFlight.removeAll()
        }
        let size = min(1024, max(32, pixelWidth))
        let key = "\(size):\(url.absoluteString)" as NSString
        if let cached = decoded.object(forKey: key) { return cached }
        var candidates = [url]
        if let fallback, fallback != url, ImageURLPolicy.original(fallback.absoluteString) != nil {
            candidates.append(fallback)
        }
        for candidate in candidates {
            let result = await data(for: candidate)
            guard !Task.isCancelled, reloadID == generation else { return nil }
            if let cached = decoded.object(forKey: key) { return cached }
            switch result {
            case .failure(.tryOriginal): continue
            case .failure: return nil
            case .success(let data):
                guard let image = Self.thumbnail(data, maxSize: size) else {
                    failures.setObject(FailureRecord(.tryOriginal), forKey: candidate as NSURL)
                    continue
                }
                encoded.setObject(data as NSData, forKey: candidate as NSURL, cost: data.count)
                decoded.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
                return image
            }
        }
        return nil
    }

    private func data(for url: URL) async -> Result<Data, ThumbnailFailure> {
        let key = url as NSURL
        if let value = encoded.object(forKey: key) { return .success(value as Data) }
        let failure = failures.object(forKey: key)
        if let failure, failure.until > Date() { return .failure(failure.reason) }
        if let task = inFlight[url] { return await task.value }

        let started = generation
        let force = failure != nil || (started > 0 && revalidated.object(forKey: key)?.intValue != started)
        let task = Task { [fetch, retryDelay] in
            var request = URLRequest(url: url)
            if force { request.cachePolicy = .reloadIgnoringLocalCacheData }
            let result = await fetch(request)
            // Only temporary failures warrant a delayed retry. A missing
            // transformed asset can use its original once, without retrying it.
            guard case .failure(.transient) = result else { return result }
            do { try await Task.sleep(for: retryDelay) } catch { return result }
            request.cachePolicy = .reloadIgnoringLocalCacheData
            return await fetch(request)
        }
        inFlight[url] = task
        let result = await task.value
        guard started == generation else { return .failure(.stop) }
        inFlight[url] = nil
        if case .failure(let reason) = result {
            failures.setObject(FailureRecord(reason), forKey: key)
            Logger(subsystem: AppIdentity.bundleIdentifier, category: "Images").warning("Image unavailable on host \(url.host ?? "unknown", privacy: .public)")
        } else {
            failures.removeObject(forKey: key)
            if force { revalidated.setObject(NSNumber(value: started), forKey: key) }
        }
        return result
    }

    private static func thumbnail(_ data: Data, maxSize: Int) -> CGImage? {
        guard data.count <= ThumbnailBody.limit,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width <= maxSize, image.height <= maxSize else { return nil }
        return image
    }
}
