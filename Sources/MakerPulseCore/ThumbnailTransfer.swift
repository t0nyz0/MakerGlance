import Foundation
import os

enum ThumbnailFailure: Error, Equatable, Sendable {
    case tryOriginal, transient, stop

    static func rejection(_ response: URLResponse, from url: URL?) -> Self? {
        guard let http = response as? HTTPURLResponse,
              NetworkOrigin.permitsRedirect(from: url, to: response.url) else { return .stop }
        switch http.statusCode {
        case 200: return response.expectedContentLength > ThumbnailBody.limit ? .stop : nil
        case 400, 403, 404, 410, 415, 422: return .tryOriginal
        case 408, 500, 502, 503, 504: return .transient
        default: return .stop
        }
    }

    static func transport(_ error: Error) -> Self {
        switch (error as? URLError)?.code {
        case .timedOut, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
             .cannotFindHost, .notConnectedToInternet: return .transient
        default: return .stop
        }
    }
}

struct ThumbnailBody: Sendable {
    static let limit = 12 * 1024 * 1024
    private(set) var bytes = Data()
    var failure: ThumbnailFailure?

    mutating func append(_ chunk: Data) -> Bool {
        guard failure == nil, chunk.count <= Self.limit - bytes.count else {
            failure = .stop
            return false
        }
        bytes.append(chunk)
        return true
    }
}

// A per-task delegate checks the response before accepting bytes and enforces
// the same budget on decompressed chunks even when Content-Length is missing.
private final class ThumbnailTransfer: NSObject, URLSessionDataDelegate, Sendable {
    let body = OSAllocatedUnfairLock(initialState: ThumbnailBody())
    let completion: CheckedContinuation<Result<Data, ThumbnailFailure>, Never>

    init(_ completion: CheckedContinuation<Result<Data, ThumbnailFailure>, Never>) {
        self.completion = completion
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let failure = ThumbnailFailure.rejection(response, from: dataTask.originalRequest?.url)
        body.withLock { $0.failure = failure }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !body.withLock({ $0.append(data) }) { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result = body.withLock { $0 }
        if let failure = result.failure {
            completion.resume(returning: .failure(failure))
        } else if let error {
            completion.resume(returning: .failure(.transport(error)))
        } else {
            completion.resume(returning: .success(result.bytes))
        }
    }
}

struct ThumbnailTransport: Sendable {
    let publicSession: URLSession
    let privateSession: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 128 * 1024 * 1024, diskPath: "MakerPulseImages")
        let cloud = URLSessionConfiguration.ephemeral
        cloud.urlCache = nil
        for settings in [config, cloud] {
            settings.httpShouldSetCookies = false
            settings.httpCookieStorage = nil
            settings.urlCredentialStorage = nil
            settings.httpMaximumConnectionsPerHost = 4
            settings.timeoutIntervalForRequest = 15
            settings.timeoutIntervalForResource = 25
        }
        publicSession = URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
        privateSession = URLSession(configuration: cloud, delegate: SameOriginRedirects(), delegateQueue: nil)
    }

    func fetch(_ request: URLRequest) async -> Result<Data, ThumbnailFailure> {
        let session = request.url?.host?.lowercased() == ImageURLPolicy.printCoverHost ? privateSession : publicSession
        return await Self.fetch(request, in: session)
    }

    static func fetch(_ request: URLRequest, in session: URLSession) async -> Result<Data, ThumbnailFailure> {
        // The shared transfer owns cancellation. A single disappearing
        // view must not cancel another view's request for the same source.
        let registration = OSAllocatedUnfairLock(initialState: URLSessionDataTask?.none)
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return .failure(.stop) }
            return await withCheckedContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = ThumbnailTransfer(continuation)
                registration.withLock { $0 = task }
                // Cancellation before registration cannot see the task.
                // Recheck after publishing it and let didComplete resume once.
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            registration.withLock { $0 }?.cancel()
        }
    }
}
