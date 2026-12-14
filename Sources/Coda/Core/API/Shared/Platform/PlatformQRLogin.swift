import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI

/// One sign-in attempt on a platform: by QR code, by a code sent to a phone,
/// or on the platform's own web page. Coda's login sheet shows the QR code, the
/// form, the status and the pickers; the platform subclass talks to the
/// platform. Kept across app switches, so returning from another app resumes
/// the same code, and what was typed is still there.
@MainActor
class PlatformQRLogin: ObservableObject {
    /// A way to sign in.
    enum Method: String, CaseIterable, Identifiable {
        case qr, sms, web
        var id: String { rawValue }
        var title: String {
            switch self {
            case .qr: return String(localized: "扫码")
            case .sms: return String(localized: "短信验证码")
            case .web: return String(localized: "网页登录")
            }
        }
    }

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
    @Published var method = Method.qr
    /// What went wrong, or what to do next, on the phone form and the web page.
    @Published var message: String?
    /// The notice that a code is on its way; `message` is for what went wrong.
    @Published var codeSent = false
    @Published var phone = ""
    @Published var smsCode = ""
    /// When another text message may be asked for; nil before the first one.
    @Published var resendDate: Date?

    /// The ways this platform offers, in the order shown.
    var methods: [Method] { [.qr] }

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

    /// Texts a code to the phone; returns the seconds until another may be sent.
    func sendSmsCode(phone: String) async throws -> Int { throw MusicProviderError.unsupported }
    func signIn(phone: String, smsCode: String) async throws -> Confirmed { throw MusicProviderError.unsupported }
    /// Opens the platform's page and waits until the user signed in there.
    func signInOnWeb() async throws -> Confirmed { throw MusicProviderError.unsupported }
    /// The user left the phone form or the web page: ends whatever it shows.
    func cancelForm() {}

    // MARK: Shared helpers

    /// The digits of a mainland China number, as typed, pasted or filled in by
    /// the system ("+86 138 …"); nil when it is not one.
    static func mainlandPhone(_ text: String) -> String? {
        var digits = text.filter { $0.isASCII && $0.isNumber }
        for prefix in ["0086", "86"] where digits.count == 11 + prefix.count && digits.hasPrefix(prefix) {
            digits.removeFirst(prefix.count)
        }
        return digits.count == 11 && digits.first == "1" ? digits : nil
    }

    static func smsCode(_ text: String) -> String? {
        let digits = text.filter { $0.isASCII && $0.isNumber }
        return (4...8).contains(digits.count) ? digits : nil
    }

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
