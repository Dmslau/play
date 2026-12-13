//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network

enum RemoteAudioSourceError: Error {
    case mp4NotSeekable
}

public class RemoteAudioSource: AudioStreamSource {
    public weak var delegate: AudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        guard let parsedHeader = parsedHeaderOutput else { return 0 }
        if let audioSize = qmcAudioSize.value, parsedHeader.fileLength > 0 {
            return min(parsedHeader.fileLength, audioSize)
        }
        return parsedHeader.fileLength
    }

    private let url: URL
    private let qmcDecryptor: QMCDecryptor?
    /// Exact audio byte count before a trailing QTag/embedded-key block in a QMC file.
    private let qmcAudioSize = Atomic<Int?>(nil)
    private let qmcTailProbed = Atomic(false)
    private let qishuiSourceURL: URL?
    private var qishuiDecryptor: QishuiAudio.StreamDecryptor?
    private var qishuiInitialData: Data?
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: NetworkingClient
    private var streamRequest: NetworkDataStream?
    /// Advanced by every `close()` (and so every seek). A request keeps the
    /// value it was opened under; its events and the bytes it already queued
    /// are dropped once it no longer matches. Cancelling a request does not
    /// stop a chunk the network queue already picked up, and that chunk, fed
    /// to the parser right after a seek, is decoded as if it came from the
    /// new offset: the audio no longer matches the time the player reports.
    private let requestGeneration = Atomic(0)

    private var additionalRequestHeaders: [String: String]

    private var parsedHeaderOutput: HTTPHeaderParserOutput?
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool

    var metadataStreamProcessor: MetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: IcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        if qmcDecryptor != nil { return 0 }
        if qishuiSourceURL != nil { return kAudioFileM4AType }
        guard let output = parsedHeaderOutput, output.typeId != 0 else {
            return audioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: RemoteMp4Restructure

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: NetStatusProvider
    var waitingForNetwork = false
    let retrierTimeout: Retrier
    /// Failures since the last audio byte. An address that never answers, or
    /// keeps dropping, must end in an error: the player only moves on to
    /// another source once it hears one.
    private var consecutiveFailures = 0
    private static let maximumFailures = 4
    /// Before any audio arrived there is nothing to keep playing while waiting.
    private static let maximumOpeningFailures = 2
    private static let openingTimeout: TimeInterval = 12

    init(networking: NetworkingClient,
         metadataStreamSource: MetadataStreamSource,
         icycastHeadersProcessor: IcycastHeadersProcessor,
         netStatusProvider: NetStatusProvider,
         retrier: Retrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String])
    {
        networkingClient = networking
        metadataStreamProcessor = metadataStreamSource
        if ContentDecryption.scheme(of: url) == .qmc,
           let ekey = EncryptedAudio.key(in: url), !ekey.isEmpty,
           let decryptor = try? QMCDecryptor(ekey: ekey) {
            qmcDecryptor = decryptor
            qishuiSourceURL = nil
            qishuiDecryptor = nil
            qishuiInitialData = nil
            let cleanURL = ContentDecryption.remote(url)
            self.url = cleanURL
            var mergedHeaders = EncryptedAudio.downloadHeaders(for: cleanURL)
            mergedHeaders["User-Agent"] = CustomAudioSource.lxUserAgent
            for (k, v) in httpHeaders { mergedHeaders[k] = v }
            additionalRequestHeaders = mergedHeaders
        } else if ContentDecryption.scheme(of: url) == .qishui {
            qmcDecryptor = nil
            qishuiSourceURL = url
            if let cached = EncryptedAudio.cachedQishuiStream(for: url) {
                qishuiDecryptor = cached.decryptor
                qishuiInitialData = cached.initialData
            } else {
                qishuiDecryptor = nil
                qishuiInitialData = nil
            }
            let cleanURL = ContentDecryption.remote(url)
            self.url = cleanURL
            var mergedHeaders: [String: String] = ["User-Agent": CustomAudioSource.lxUserAgent]
            for (k, v) in httpHeaders { mergedHeaders[k] = v }
            additionalRequestHeaders = mergedHeaders
        } else {
            qmcDecryptor = nil
            qishuiSourceURL = nil
            qishuiDecryptor = nil
            qishuiInitialData = nil
            self.url = url
            additionalRequestHeaders = httpHeaders
        }
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        retrierTimeout = retrier
        mp4Restructure = RemoteMp4Restructure(url: self.url, networking: networkingClient)
        startNetworkService()
    }
    
    convenience init(networking: NetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        let metadataParser = MetadataParser()
        let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = NetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = IcycastHeadersProcessor()
        let retrierTimeout = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: nil)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        requestGeneration.write { $0 &+= 1 }
        retrierTimeout.cancel()
        streamOperationQueue.isSuspended = false
        streamOperationQueue.cancelAllOperations()
        if let streamTask = streamRequest {
            streamTask.cancel()
            networkingClient.remove(task: streamTask)
        }
        streamRequest = nil
    }

    public func seek(at offset: Int) {
        close()

        relativePosition = 0
        seekOffset = offset

        if !supportsSeek, offset != relativePosition {
            return
        }

        mp4Restructure.clear()
        retrierTimeout.cancel()
        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: offset)
    }

    public func suspend() {
        streamOperationQueue.isSuspended = true
    }

    public func resume() {
        streamOperationQueue.isSuspended = false
    }

    // MARK: Private

    private func startNetworkService() {
        netStatusService.start { [weak self] connection in
            guard let self = self else { return }
            guard connection.isConnected else { return }
            if self.waitingForNetwork {
                self.seek(at: self.supportsSeek ? self.position : 0)
                self.waitingForNetwork = false
            }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == requestGeneration.value
    }

    private func performOpen(seek seekOffset: Int) {
        let generation = requestGeneration.value
        if seekOffset == 0 {
            if let qishuiURL = qishuiSourceURL, qishuiDecryptor == nil {
                let queue = underlyingQueue
                nonisolated(unsafe) weak let weakSelf = self
                Task.detached(priority: .userInitiated) {
                    let context = await EncryptedAudio.resolveQishuiStream(for: qishuiURL)
                    queue.async {
                        guard let strongSelf = weakSelf, strongSelf.isCurrent(generation) else { return }
                        guard let context else {
                            strongSelf.delegate?.errorOccurred(source: strongSelf, error: QishuiAudioError.encryptedAudio)
                            return
                        }
                        strongSelf.qishuiDecryptor = context.decryptor
                        strongSelf.qishuiInitialData = context.initialData
                        strongSelf.openFromStart(generation: generation)
                    }
                }
                return
            }
            openFromStart(generation: generation)
        } else {
            if mp4Restructure.dataOptimized {
                let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
                doPerfomOpen(seek: adjustedOffset, generation: generation)
            } else {
                doPerfomOpen(seek: seekOffset, generation: generation)
            }
        }
    }

    private func openFromStart(generation: Int) {
        initialRequest(generation: generation) { [weak self] in
            guard let self else { return }
            if self.qishuiDecryptor != nil {
                if self.supportsSeek, let initial = self.qishuiInitialData, !initial.isEmpty {
                    let total = self.parsedHeaderOutput?.fileLength ?? 0
                    if total > 0, initial.count >= total {
                        let full = Data(initial.prefix(total))
                        self.addStreamOperation(generation: generation) {
                            let audioCount = self.processAudio(data: full)
                            self.relativePosition += audioCount
                        }
                        self.addCompletionOperation { [weak self] in
                            guard let self, self.isCurrent(generation) else { return }
                            self.delegate?.endOfFileOccurred(source: self)
                        }
                        self.streamOperationQueue.isSuspended = false
                    } else {
                        self.addStreamOperation(generation: generation) {
                            let audioCount = self.processAudio(data: initial)
                            self.relativePosition += audioCount
                        }
                        self.doPerfomOpen(seek: initial.count, generation: generation)
                    }
                } else {
                    self.doPerfomOpen(seek: 0, generation: generation)
                }
            } else if self.qmcDecryptor == nil, self.parsedHeaderOutput?.isMp4 == true {
                self.handleMp4Files(generation: generation)
            } else {
                self.doPerfomOpen(seek: 0, generation: generation)
            }
        }
    }

    private func doPerfomOpen(seek seekOffset: Int, generation: Int) {
        guard isCurrent(generation) else { return }
        let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset)
        streamRequest = networkingClient.stream(request: urlRequest)
            .responseStream { [weak self] event in
                guard let self = self, self.isCurrent(generation) else { return }
                self.handleResponse(event: event, generation: generation)
            }
            .resume()

        metadataStreamProcessor.delegate = self
    }

    private func initialRequest(generation: Int, completion: @escaping () -> Void) {
        let urlRequest = fetchUrlForPartialContent(with: url)
        let task: NetworkDataStream = networkingClient.stream(request: urlRequest)
        // Owned like the main stream, so close() also stops a pending probe.
        streamRequest = task
        task.responseStream { [weak self, weak task] event in
            guard let self, self.isCurrent(generation) else { return }
            switch event {
            case let .response(urlResponse):
                if let task {
                    task.cancel()
                    self.networkingClient.remove(task: task)
                }
                self.streamRequest = nil
                // A server that refuses the range probe may still serve the file.
                if let status = urlResponse?.statusCode, [405, 416, 501].contains(status) {
                    self.doPerfomOpen(seek: 0, generation: generation)
                    return
                }
                self.parseResponseHeader(response: urlResponse)
                if let status = urlResponse?.statusCode, status >= 300 { return }
                completion()
            case let .stream(.failure(error)):
                self.handleFailedStreamEvent(error: error)
            case let .complete(event):
                // Ended before any response: treat it like a dropped connection.
                self.handleFailedStreamEvent(error: event.error ?? URLError(.badServerResponse))
            case .stream(.success):
                break
            }
        }.resume()
    }

    private func handleMp4Files(generation: Int) {
        mp4Restructure.optimizeIfNeeded { [weak self] result in
            guard let self, self.isCurrent(generation) else { return }
            switch result {
            case let .success(value):
                if let value {
                    self.addStreamOperation(generation: generation) {
                        let audioCount = self.processAudio(data: value.initialData)
                        self.relativePosition += audioCount
                    }
                    self.doPerfomOpen(seek: value.mdatOffset, generation: generation)
                } else {
                    self.doPerfomOpen(seek: 0, generation: generation)
                }
            case let .failure(failure):
                self.delegate?.errorOccurred(source: self, error: failure)
            }
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: NetworkDataStream.ResponseEvent, generation: Int) {
        switch event {
        case let .response(urlResponse):
            parseResponseHeader(response: urlResponse)
            streamOperationQueue.isSuspended = false
        case let .stream(.success(response)):
            handleSuccessfulStreamEvent(response: response, generation: generation)
        case let .stream(.failure(error)):
            handleFailedStreamEvent(error: error)
        case let .complete(event):
            if let error = event.error {
                delegate?.errorOccurred(source: self, error: error)
            } else {
                addCompletionOperation { [weak self] in
                    guard let self = self, self.isCurrent(generation) else { return }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            }
        }
    }

    private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response, generation: Int) {
        guard let audioData = response.data else {
            delegate?.errorOccurred(source: self, error: NetworkError.missingData)
            return
        }
        if let status = response.response?.statusCode, status >= 300 { return }
        if !audioData.isEmpty { consecutiveFailures = 0 }
        addStreamOperation(generation: generation) { [weak self] in
            guard let self = self else { return }
            if self.shouldTryParsingIcycastHeaders {
                let (header, extractedAudio) = self.icycastHeadersProcessor.process(data: audioData)
                if let header = header {
                    self.shouldTryParsingIcycastHeaders = false
                    let parser = IcycastHeaderParser()
                    self.parsedHeaderOutput = parser.parse(input: header)
                    if let metadataStep = self.parsedHeaderOutput?.metadataStep {
                        self.metadataStreamProcessor.metadataAvailable(step: metadataStep)
                    }
                }
                let audioCount = self.processAudio(data: extractedAudio)
                self.relativePosition += audioCount
                return
            }
            let audioCount = self.processAudio(data: audioData)
            self.relativePosition += audioCount
        }
    }

    private func handleFailedStreamEvent(error: Error) {
        if !netStatusService.isConnected {
            waitingForNetwork = true
            return
        }
        waitingForNetwork = false
        consecutiveFailures += 1
        let limit = position > 0 ? Self.maximumFailures : Self.maximumOpeningFailures
        guard consecutiveFailures < limit, !Self.isPermanent(error) else {
            delegate?.errorOccurred(source: self, error: error)
            return
        }
        retryOnError()
    }

    /// Certificate and address errors that the same URL will hit every time.
    private static func isPermanent(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                NSURLErrorServerCertificateNotYetValid, NSURLErrorBadURL, NSURLErrorUnsupportedURL,
                NSURLErrorAppTransportSecurityRequiresSecureConnection].contains(error.code)
    }

    /// Processing audio data, extracting metadata and decrypting QMC streams on the fly.
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of raw bytes consumed.
    private func processAudio(data: Data) -> Int {
        if let decryptor = qmcDecryptor {
            let offset = position
            var slice = data
            if let limit = qmcAudioSize.value {
                if offset >= limit { return data.count }
                if offset + slice.count > limit {
                    slice = slice.prefix(limit - offset)
                }
            }
            if !slice.isEmpty {
                let decrypted = decryptor.decrypt(slice, offset: offset)
                delegate?.dataAvailable(source: self, data: decrypted)
            }
            return data.count
        }
        if let decryptor = qishuiDecryptor {
            let offset = position
            if !data.isEmpty {
                let decrypted = decryptor.decrypt(data, offset: offset)
                delegate?.dataAvailable(source: self, data: decrypted)
            }
            return data.count
        }
        if metadataStreamProcessor.canProcessMetadata {
            let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
            delegate?.dataAvailable(source: self, data: extractedAudioData)
            return extractedAudioData.count
        } else {
            delegate?.dataAvailable(source: self, data: data)
            return data.count
        }
    }

    /// Asynchronously checks the last 1 KB of a QMC stream so trailing QTag
    /// metadata is omitted before EOF without delaying startup.
    private func probeQMCTailIfNeeded(fileLength: Int) {
        guard qmcDecryptor != nil, fileLength > 1024, !qmcTailProbed.value else { return }
        qmcTailProbed.write { $0 = true }
        let targetURL = url
        let headers = additionalRequestHeaders
        let audioSize = qmcAudioSize
        Task.detached(priority: .utility) {
            var request = URLRequest(url: targetURL, timeoutInterval: 6)
            request.setValue("bytes=\(fileLength - 1024)-\(fileLength - 1)", forHTTPHeaderField: "Range")
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 206, !data.isEmpty else { return }
            if let embedded = QMCDecryptor.embeddedKey(tail: [UInt8](data), fileSize: fileLength) {
                audioSize.write { $0 = embedded.audioSize }
            }
        }
    }

    private func parseResponseHeader(response: HTTPURLResponse?) {
        guard let response = response else { return }
        let httpStatusCode = response.statusCode
        let parser = HTTPHeaderParser()
        parsedHeaderOutput = parser.parse(input: response)

        if parsedHeaderOutput == nil {
            shouldTryParsingIcycastHeaders = true
            checkHTTP(statusCode: httpStatusCode)
            return
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if let acceptRanges = parser.value(forHTTPHeaderField: HeaderField.acceptRanges, in: response) {
            supportsSeek = acceptRanges != "none"
        }

        if let total = parsedHeaderOutput?.fileLength, total > 1024 {
            probeQMCTailIfNeeded(fileLength: total)
        }

        // check to see if we have metadata to process
        if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
        }
        checkHTTP(statusCode: httpStatusCode)
    }

    private func checkHTTP(statusCode: Int) {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: NetworkError.badStatus(statusCode)
            )
        }
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = Self.openingTimeout
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    private func retryOnError() {
        retrierTimeout.retry { [weak self] in
            guard let self = self else { return }
            self.seek(at: self.supportsSeek ? self.position : 0)
        }
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    /// Runs on the source's queue, after any `close()` issued before it, so
    /// the generation check there is the one that keeps stale bytes out.
    private func addStreamOperation(generation: Int, _ block: @escaping () -> Void) {
        let operation = BlockOperation { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            block()
        }
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension RemoteAudioSource: MetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}
