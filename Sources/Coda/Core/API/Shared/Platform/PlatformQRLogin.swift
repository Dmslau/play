import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI

/// One QR sign-in attempt on a platform. Coda's login sheet shows the code,
/// the status and the channel picker; the platform subclass fetches the code
/// and waits for confirmation. Kept across app switches, so returning from
/// the official app resumes the same code instead of asking for a new one.
@MainActor
class PlatformQRLogin: ObservableObject {
    struct Channel: Identifiable, Hashable {
        let id: String
        let name: String
    }

    struct Confirmed {
        let credentials: [String: String]
        let nickname: String
    }

    @Published var image: PlatformImage?
    @Published var status = String(localized: "正在获取二维码…")
    @Published var channel: Channel?

    /// Choices of code (QQ: QQ, WeChat, QQ Music App); empty when there is one.
    var channels: [Channel] { [] }
    /// The line above the code: which app scans it.
    var prompt: String { "" }
    /// Same-device advice for channels whose app may not read a code from the photo library.
    var singleDeviceHint: String? { nil }
    /// A check the platform puts over the code (Qishui's security verification).
    var verification: AnyView? { nil }
    func cancelVerification() {}
    /// A code is waiting for confirmation and can be picked up after an app switch.
    var hasPendingCode: Bool { false }
    /// Whether the sheet keeps the app-switch watcher on even without a pending code.
    var watchesForeground: Bool { hasPendingCode }
    /// Whether returning to the app should rerun `run()` for the pending code.
    var canResume: Bool { hasPendingCode }

    /// Shows a new code (or resumes the pending one) and waits until the
    /// login is confirmed. Nil when the code expired or the platform refused
    /// it; `status` then says so.
    func run() async throws -> Confirmed? { nil }
    /// Forgets the pending code, so the next run shows a new one.
    func discardPendingCode() {}
    /// The sheet went away.
    func cancel() {}

    // MARK: Shared helpers

    enum PollResult {
        case waiting, scanned, expired
        case error(String)
        case success(Confirmed)
    }

    /// Consecutive transient failures tolerated while the app is backgrounded.
    static let maxTransientFailures = 15

    /// Clears the code before a new one is fetched.
    func beginNewCode() {
        image = nil
        status = String(localized: "正在获取二维码…")
    }

    /// Polls a code every 3 s, riding out network errors from being backgrounded.
    /// `app` names where the user confirms after scanning.
    func poll(confirmingIn app: String, _ once: @escaping @MainActor () async throws -> PollResult) async throws -> Confirmed? {
        var failures = 0
        while !Task.isCancelled {
            try await QRLoginForeground.pause(seconds: 3)
            let result: PollResult
            do {
                result = try await QRLoginForeground.request { try await once() }
                failures = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures += 1
                if failures >= Self.maxTransientFailures { throw error }
                continue
            }
            try Task.checkCancellation()
            switch result {
            case .waiting: status = String(localized: "等待扫码")
            case .scanned: status = String(localized: "已扫码，请在\(app)中确认")
            case .expired: discardPendingCode(); status = String(localized: "二维码已过期，请刷新"); return nil
            case .error(let message): discardPendingCode(); status = message; return nil
            case .success(let confirmed): discardPendingCode(); return confirmed
            }
        }
        throw CancellationError()
    }

    static func qrImage(_ value: String) -> PlatformImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        guard let output = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cg, size: NSSize(width: 200, height: 200))
        #else
        return UIImage(cgImage: cg)
        #endif
    }

    static func singleDeviceHint(app: String) -> String {
        String(localized: "只有一台设备？截图二维码，到\(app)的扫一扫里从相册识别，然后回到这里。尚未确认是否支持相册识别，可能同时需要另一个设备用以登录")
    }
}
