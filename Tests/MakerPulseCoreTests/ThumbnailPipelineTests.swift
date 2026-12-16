import CoreGraphics
import ImageIO
import os
import XCTest
@testable import MakerPulseCore

private actor ImageFixtures {
    var replies: [Result<Data, ThumbnailFailure>]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Result<Data, ThumbnailFailure>]) { self.replies = replies }

    func fetch(_ request: URLRequest) async -> Result<Data, ThumbnailFailure> {
        requests.append(request)
        return replies.isEmpty ? .failure(.stop) : replies.removeFirst()
    }
}

// Exercise the real URLSession data delegate without touching a network or disk.
private final class ImageProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let status = request.url?.lastPathComponent == "missing" ? 404 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([1, 2]))
        client?.urlProtocol(self, didLoad: Data([3, 4]))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class WaitingImageProtocol: URLProtocol, @unchecked Sendable {
    typealias Events = (started: XCTestExpectation, stopped: XCTestExpectation)
    static let pending = OSAllocatedUnfairLock(initialState: [URL: Events]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.pending.withLock { $0[request.url!] }?.started.fulfill()
    }

    override func stopLoading() {
        Self.pending.withLock { $0[request.url!] }?.stopped.fulfill()
    }
}

final class ThumbnailPipelineTests: XCTestCase {
    private let original = URL(string: "https://cdn.bblmw.com/example.png")!
    private let signed = URL(string: "https://\(ImageURLPolicy.printCoverHost)/photo.png?signature=mock%2Ftoken&expires=20")!

    private func png() throws -> Data {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 1600, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(bitmap.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testMissingThumbnailAndOriginalAreAttemptedOnlyOnce() async throws {
        let thumbnail = try XCTUnwrap(ImageURLPolicy.thumbnail(original.absoluteString))
        let fixture = ImageFixtures([.failure(.tryOriginal), .failure(.tryOriginal)])
        let loader = ThumbnailPipeline(retryDelay: .zero, fetch: fixture.fetch)
        for _ in 0..<3 {
            let image = await loader.load(thumbnail, fallback: original)
            XCTAssertNil(image)
        }
        let requests = await fixture.requests
        XCTAssertEqual(requests.compactMap(\.url), [thumbnail, original])
    }

    func testExpiredSignedURLStaysUnmodifiedAndManualReloadBypassesFailures() async throws {
        let fixture = ImageFixtures([.failure(.tryOriginal), .success(try png())])
        let loader = ThumbnailPipeline(retryDelay: .zero, fetch: fixture.fetch)
        let expired = await loader.load(signed, fallback: signed)
        XCTAssertNil(expired)
        let fresh = await loader.load(signed, fallback: signed, reloadID: 1)
        XCTAssertNotNil(fresh)
        let requests = await fixture.requests
        XCTAssertEqual(requests.compactMap { $0.url?.absoluteString }, [signed.absoluteString, signed.absoluteString])
        XCTAssertEqual(requests.last?.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testManualReloadBypassesBothCachesAndRejectsOlderGeneration() async throws {
        let data = try png()
        let fixture = ImageFixtures([.success(data), .success(data)])
        let loader = ThumbnailPipeline(retryDelay: .zero, fetch: fixture.fetch)
        for generation in [0, 0, 1, 1] {
            let image = await loader.load(original, pixelWidth: 96, reloadID: generation)
            XCTAssertEqual(image?.width, 96)
        }
        let late = await loader.load(original, reloadID: 0)
        XCTAssertNil(late)
        let requests = await fixture.requests
        XCTAssertEqual(requests.map(\.cachePolicy), [.useProtocolCachePolicy, .reloadIgnoringLocalCacheData])
    }

    func testSharedSignedOriginalUsesOneDownloadAndDistinctBoundedSizes() async throws {
        let fixture = ImageFixtures([.success(try png())])
        let loader = ThumbnailPipeline(retryDelay: .zero, fetch: fixture.fetch)
        let url = signed
        async let small = loader.load(url, pixelWidth: 96)
        async let large = loader.load(url, pixelWidth: Int.max)
        let (a, b) = await (small, large)
        XCTAssertEqual(a?.width, 96)
        XCTAssertEqual(a?.height, 48)
        XCTAssertEqual(b?.width, 1024)
        XCTAssertEqual(b?.height, 512)
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testInvalidThumbnailFallsBackToDownsampledOriginal() async throws {
        let thumbnail = try XCTUnwrap(ImageURLPolicy.thumbnail(original.absoluteString))
        let fixture = ImageFixtures([.success(Data("Not a picture".utf8)), .success(try png())])
        let loader = ThumbnailPipeline(retryDelay: .zero, fetch: fixture.fetch)
        let image = await loader.load(thumbnail, fallback: original, pixelWidth: 160)
        XCTAssertEqual(image?.width, 160)
        let requests = await fixture.requests
        XCTAssertEqual(requests.compactMap(\.url), [thumbnail, original])
    }

    func testTransientErrorsRetryOnceAndRateLimitsDoNotFallBack() async throws {
        let thumbnail = try XCTUnwrap(ImageURLPolicy.thumbnail(original.absoluteString))
        let fixture = ImageFixtures([.failure(.transient), .failure(.transient), .failure(.stop)])
        let loader = ThumbnailPipeline(retryDelay: .zero, fetch: fixture.fetch)
        let offline = await loader.load(thumbnail, fallback: original)
        let limited = await loader.load(thumbnail, fallback: original, reloadID: 1)
        XCTAssertNil(offline)
        XCTAssertNil(limited)
        let requests = await fixture.requests
        XCTAssertEqual(requests.compactMap(\.url), [thumbnail, thumbnail, thumbnail])
        XCTAssertEqual(requests[1].cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testResponseStatusOriginAndByteLimits() {
        func rejection(_ status: Int, url: URL, length: Int = 1) -> ThumbnailFailure? {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": String(length)])!
            return ThumbnailFailure.rejection(response, from: original)
        }
        XCTAssertNil(rejection(200, url: original, length: ThumbnailBody.limit))
        XCTAssertEqual(rejection(200, url: original, length: ThumbnailBody.limit + 1), .stop)
        XCTAssertEqual(rejection(200, url: signed), .stop)
        XCTAssertEqual(rejection(403, url: original), .tryOriginal)
        XCTAssertEqual(rejection(404, url: original), .tryOriginal)
        XCTAssertEqual(rejection(429, url: original), .stop)
        XCTAssertEqual(rejection(503, url: original), .transient)
        XCTAssertEqual(ThumbnailFailure.transport(URLError(.timedOut)), .transient)
        XCTAssertEqual(ThumbnailFailure.transport(URLError(.cancelled)), .stop)
        var body = ThumbnailBody()
        XCTAssertTrue(body.append(Data(count: ThumbnailBody.limit)))
        XCTAssertFalse(body.append(Data([1])))
        XCTAssertEqual(body.failure, .stop)
        XCTAssertEqual(body.bytes.count, ThumbnailBody.limit)
    }

    func testSessionDelegateDeliversChunksAndRejectsBadStatus() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageProtocol.self]
        let session = URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let result = await ThumbnailTransport.fetch(URLRequest(url: original), in: session)
        XCTAssertEqual(result, .success(Data([1, 2, 3, 4])))
        let missing = await ThumbnailTransport.fetch(URLRequest(url: original.appendingPathComponent("missing")), in: session)
        XCTAssertEqual(missing, .failure(.tryOriginal))
    }

    func testSignedURLWithUppercaseHostRetainsExactQuery() {
        let raw = "https://\(ImageURLPolicy.printCoverHost.uppercased())/image.png?sig=A%2Bb%2Fc&expires=1"
        XCTAssertEqual(ImageURLPolicy.thumbnail(raw, pixelWidth: 200)?.absoluteString, raw)
    }

    func testManualReloadCancelsPriorURLSessionTransfer() async throws {
        let url = original.appendingPathComponent(UUID().uuidString)
        let started = expectation(description: "Initial transfer started")
        let stopped = expectation(description: "Superseded transfer canceled")
        WaitingImageProtocol.pending.withLock { $0[url] = (started, stopped) }
        defer { WaitingImageProtocol.pending.withLock { $0[url] = nil } }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WaitingImageProtocol.self]
        let session = URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
        let image = try png()
        let loader = ThumbnailPipeline { request in
            if request.cachePolicy == .reloadIgnoringLocalCacheData { return .success(image) }
            return await ThumbnailTransport.fetch(request, in: session)
        }
        let previous = Task { await loader.load(url) }
        await fulfillment(of: [started], timeout: 5)
        let fresh = await loader.load(url, reloadID: 1)
        XCTAssertNotNil(fresh)
        await fulfillment(of: [stopped], timeout: 5)
        session.invalidateAndCancel()
        let stale = await previous.value
        XCTAssertNil(stale)
    }

    func testCancellationBeforeRegistrationNeverStartsTransfer() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageProtocol.self]
        let session = URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: original)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ThumbnailTransport.fetch(request, in: session)
        }
        let result = await cancelled.value
        XCTAssertEqual(result, .failure(.stop))
    }
}
