import Foundation
import os

struct CompletedDownload: Codable {
    let token: String
    let statusCode: Int
    let mimeType: String?
    let fileName: String
}

enum DownloadFileProtection {
    static func prepareDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try protect(url)
    }
    static func protect(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
}

enum DownloadTransportEvent {
    case progress(token: String, received: Int64, expected: Int64)
    case waiting(token: String)
    case finished(CompletedDownload)
    case failed(token: String, domain: String, code: Int, resumeData: Data?)
    case backgroundEventsFinished
}

@MainActor
protocol DownloadTransport: AnyObject {
    var events: AsyncStream<DownloadTransportEvent> { get }
    var inbox: URL { get }
    /// Active task tokens and the bytes already written by URLSession.
    func restoreTasks() async -> [String: Int64]
    func completedDownloads() throws -> [CompletedDownload]
    func start(resource: OfflineAudioResource, token: String, allowsMetered: Bool, resumeData: Data?)
    func pause(token: String) async -> Data?
    func cancel(token: String)
    func acknowledge(_ receipt: CompletedDownload)
}

/// The delegate first moves system temporary files into a durable inbox. The
/// receipt lets the manager recover a completion even if the app dies before
/// importing the audio or saving its final job state.
final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let inbox: URL
    let continuation: AsyncStream<DownloadTransportEvent>.Continuation
    /// Called instead of reporting a failure when the system refuses the
    /// background session itself, so the transfer can move to a foreground one.
    var backgroundUnavailable: (@Sendable (_ token: String, _ request: URLRequest?) -> Void)?
    private var progressDates: [String: Date] = [:]
    /// Background transfers whose finished file this process could not take;
    /// read on whichever session queue completes the task.
    private let handoffFailures = OSAllocatedUnfairLock(initialState: Set<String>())

    init(inbox: URL, continuation: AsyncStream<DownloadTransportEvent>.Continuation) {
        self.inbox = inbox
        self.continuation = continuation
    }

    /// Takes the system's temporary file. A re-signed (sideloaded) build may
    /// be allowed only to read the daemon's file, so a refused move (Cocoa
    /// 513) falls back to copying its bytes into a file of this app's own.
    static func receive(_ location: URL, to destination: URL) throws {
        let manager = FileManager.default
        do {
            try manager.moveItem(at: location, to: destination)
            return
        } catch {
            RunLog.warning(.download, "移动系统下载文件失败，改为复制：\(describe(error))")
            try? manager.removeItem(at: destination)
        }
        let input = try FileHandle(forReadingFrom: location)
        defer { try? input.close() }
        guard manager.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        try? manager.removeItem(at: location)
    }

    /// Protection is hardening, not a requirement: iOS already gives app
    /// files this class, so a refusal must not throw away a finished download.
    static func protectIfPossible(_ url: URL) {
        do { try DownloadFileProtection.protect(url) } catch {
            RunLog.warning(.download, "无法设置下载文件保护属性：\(describe(error))")
        }
    }

    /// Domain and code down the underlying chain, e.g. `NSCocoaErrorDomain 513 / NSPOSIXErrorDomain 1`.
    static func describe(_ error: Error) -> String {
        var parts: [String] = []
        var value: NSError? = error as NSError
        while let current = value, parts.count < 3 {
            parts.append("\(current.domain) \(current.code)")
            value = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " / ")
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let token = downloadTask.taskDescription, Self.validToken(token) else { return }
        guard let response = downloadTask.response as? HTTPURLResponse else {
            continuation.yield(.failed(token: token, domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse, resumeData: nil))
            return
        }
        if let url = response.url { NeteaseCDNHost.markReachable(url) }
        let fileName = "\(token).audio"
        let destination = inbox.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            Self.protectIfPossible(inbox)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            // An encrypted file from a custom source is stored decrypted; its
            // key rides in the request's fragment, never sent to the server.
            if let lock = try downloadTask.originalRequest?.url.flatMap(ContentDecryption.fileLock(for:)) {
                _ = try lock.decryptFile(location, to: destination, keepsTrailer: true)
            } else {
                try Self.receive(location, to: destination)
            }
            Self.protectIfPossible(destination)
            let receipt = CompletedDownload(token: token, statusCode: response.statusCode, mimeType: response.mimeType, fileName: fileName)
            let receiptURL = inbox.appendingPathComponent("\(token).json")
            try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
            Self.protectIfPossible(receiptURL)
            continuation.yield(.finished(receipt))
        } catch {
            try? FileManager.default.removeItem(at: destination)
            RunLog.error(.download, "无法接收系统下载的文件：\(Self.describe(error))")
            // The background daemon's file is out of reach for this build:
            // fetch it again on a foreground session once the task completes.
            if session.configuration.identifier != nil, backgroundUnavailable != nil {
                handoffFailures.withLock { _ = $0.insert(token) }
                return
            }
            let error = error as NSError
            continuation.yield(.failed(token: token, domain: error.domain, code: error.code, resumeData: nil))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let token = downloadTask.taskDescription else { return }
        let now = Date()
        guard now.timeIntervalSince(progressDates[token] ?? .distantPast) >= 0.25 || totalBytesWritten == totalBytesExpectedToWrite else { return }
        progressDates[token] = now
        continuation.yield(.progress(token: token, received: totalBytesWritten, expected: totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        if let token = task.taskDescription { continuation.yield(.waiting(token: token)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let token = task.taskDescription else { return }
        progressDates[token] = nil
        if let url = task.response?.url { NeteaseCDNHost.markReachable(url) }
        let handoffFailed = handoffFailures.withLock { $0.remove(token) != nil }
        if handoffFailed, error == nil, let fallback = backgroundUnavailable {
            RunLog.warning(.download, "后台下载的文件无法读取，改为前台重新下载")
            fallback(token, task.originalRequest)
            return
        }
        guard let error = error as NSError? else { return }
        if session.configuration.identifier != nil, error.domain == NSURLErrorDomain,
           Self.backgroundSessionUnavailableCodes.contains(error.code), let fallback = backgroundUnavailable {
            fallback(token, task.originalRequest)
            return
        }
        if task.response == nil, let url = task.currentRequest?.url ?? task.originalRequest?.url {
            _ = NeteaseCDNHost.failover(from: url, after: error)
        }
        continuation.yield(.failed(token: token, domain: error.domain, code: error.code,
                                   resumeData: error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        continuation.yield(.backgroundEventsFinished)
    }

    /// The system will not run this process's background session: it needs a
    /// shared container, another process holds the identifier (-996), or the
    /// daemon finished the transfer but could not hand the file to this
    /// sandbox (-3000). Re-signed (sideloaded) builds hit these even though
    /// the same build works when installed from Xcode.
    static let backgroundSessionUnavailableCodes: Set<Int> = [
        NSURLErrorBackgroundSessionRequiresSharedContainer,
        NSURLErrorBackgroundSessionInUseByAnotherProcess,
        NSURLErrorCannotCreateFile,
        NSURLErrorCannotMoveFile,
    ]

    static func validToken(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
        return parts.count == 2 && parts.allSatisfy { UUID(uuidString: String($0)) != nil }
    }
}

@MainActor
final class BackgroundDownloadTransport: DownloadTransport {
    nonisolated static let identifier = CodaIdentity.namespace + ".offline-downloads.v1"
    let events: AsyncStream<DownloadTransportEvent>
    let inbox: URL
    private let session: URLSession
    private let delegate: DownloadSessionDelegate
    private var tasks: [String: URLSessionDownloadTask] = [:]
    /// Used once the system refuses the background session; transfers then
    /// only progress while the app runs.
    private var foregroundSession: URLSession?

    init(inbox: URL, backgroundIdentifier: String? = BackgroundDownloadTransport.identifier) {
        self.inbox = inbox
        let stream = AsyncStream<DownloadTransportEvent>.makeStream()
        events = stream.stream
        delegate = DownloadSessionDelegate(inbox: inbox, continuation: stream.continuation)
        let config = backgroundIdentifier.map(URLSessionConfiguration.background(withIdentifier:)) ?? .ephemeral
        config.waitsForConnectivity = true
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 2
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        if backgroundIdentifier != nil {
            delegate.backgroundUnavailable = { [weak self] token, request in
                Task { @MainActor in self?.moveToForeground(token: token, request: request) }
            }
        }
    }

    private func makeForegroundSession() -> URLSession {
        if let foregroundSession { return foregroundSession }
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 2
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let created = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        foregroundSession = created
        return created
    }

    private func moveToForeground(token: String, request: URLRequest?) {
        // Paused, cancelled or restarted meanwhile: the manager no longer expects this task.
        guard tasks[token]?.state == .completed else { return }
        guard let request else {
            tasks[token] = nil
            delegate.continuation.yield(.failed(token: token, domain: NSURLErrorDomain,
                                                code: NSURLErrorBackgroundSessionInUseByAnotherProcess, resumeData: nil))
            return
        }
        let task = makeForegroundSession().downloadTask(with: request)
        task.taskDescription = token
        tasks[token] = task
        task.resume()
    }

    func restoreTasks() async -> [String: Int64] {
        let existing = await session.allTasks
        var received: [String: Int64] = [:]
        for task in existing {
            guard let download = task as? URLSessionDownloadTask, let token = task.taskDescription,
                  DownloadSessionDelegate.validToken(token) else { task.cancel(); continue }
            tasks[token] = download
            received[token] = max(0, download.countOfBytesReceived)
        }
        return received
    }

    func completedDownloads() throws -> [CompletedDownload] {
        guard FileManager.default.fileExists(atPath: inbox.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let receipt = try? JSONDecoder().decode(CompletedDownload.self, from: Data(contentsOf: url)),
                      DownloadSessionDelegate.validToken(receipt.token), receipt.fileName == "\(receipt.token).audio" else { return nil }
                return receipt
            }
    }

    func start(resource: OfflineAudioResource, token: String, allowsMetered: Bool, resumeData: Data?) {
        let preferred = NeteaseCDNHost.preferred(for: resource.url)
        var request = URLRequest(url: preferred)
        request.allowsCellularAccess = allowsMetered
        request.allowsExpensiveNetworkAccess = allowsMetered
        request.allowsConstrainedNetworkAccess = allowsMetered
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // Fetched the way LX Music's downloader fetches it.
        if resource.descriptor.identity.source == CustomSourceDownload.source {
            request.setValue(CustomAudioSource.lxUserAgent, forHTTPHeaderField: "User-Agent")
        }
        let session = foregroundSession ?? session
        let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: request)
        task.taskDescription = token
        tasks[token] = task
        task.resume()
    }

    func pause(token: String) async -> Data? {
        guard let task = tasks.removeValue(forKey: token) else { return nil }
        return await withCheckedContinuation { continuation in
            task.cancel { continuation.resume(returning: $0) }
        }
    }

    func cancel(token: String) { tasks.removeValue(forKey: token)?.cancel() }

    func acknowledge(_ receipt: CompletedDownload) {
        tasks[receipt.token] = nil
        try? FileManager.default.removeItem(at: inbox.appendingPathComponent(receipt.fileName))
        try? FileManager.default.removeItem(at: inbox.appendingPathComponent("\(receipt.token).json"))
    }

    func shutdown() {
        session.invalidateAndCancel()
        foregroundSession?.invalidateAndCancel()
        delegate.continuation.finish()
    }
}
