import Foundation
import Testing
@testable import CodaCore

private final class NonHTTPDownloadTask: URLSessionDownloadTask, @unchecked Sendable {
    override var response: URLResponse? {
        URLResponse(url: URL(string: "file:///audio")!, mimeType: "audio/mpeg", expectedContentLength: 0, textEncodingName: nil)
    }
}

@Suite("Background download response validation")
struct BackgroundDownloadTransportTests {
    @Test func nonHTTPResponseReportsFailureForItsJob() async {
        let stream = AsyncStream<DownloadTransportEvent>.makeStream()
        let delegate = DownloadSessionDelegate(inbox: FileManager.default.temporaryDirectory, continuation: stream.continuation)
        let task = NonHTTPDownloadTask()
        let token = "\(UUID()).\(UUID())"
        task.taskDescription = token
        delegate.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: URL(fileURLWithPath: "/unused"))
        stream.continuation.finish()
        var iterator = stream.stream.makeAsyncIterator()
        guard case let .failed(received, domain, code, data) = await iterator.next() else {
            Issue.record("A non-HTTP response did not emit a failure")
            return
        }
        #expect(received == token && domain == NSURLErrorDomain && code == NSURLErrorBadServerResponse && data == nil)
    }

    /// A re-signed build may only read the daemon's file; a refused move
    /// (Cocoa 513) must still deliver the bytes.
    @Test func refusedMoveFallsBackToCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let locked = root.appendingPathComponent("daemon")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let source = locked.appendingPathComponent("CFNetworkDownload.tmp")
        let bytes = Data((0..<(3 << 20)).map { UInt8($0 & 0xff) })
        try bytes.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let destination = root.appendingPathComponent("token.audio")
        #expect(throws: (any Error).self) { try FileManager.default.moveItem(at: source, to: destination) }
        try DownloadSessionDelegate.receive(source, to: destination)
        #expect(try Data(contentsOf: destination) == bytes)
    }
}
