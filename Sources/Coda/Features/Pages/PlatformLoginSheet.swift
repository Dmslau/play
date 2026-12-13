import SwiftUI

/// Coda's QR sign-in page for any platform that offers one: the platform's
/// `PlatformQRLogin` fetches the code and waits; this page only shows it. The
/// sign-in itself lives in `PlatformLoginSession`, because this view may be
/// rebuilt on every app switch.
struct PlatformLoginSheet: View {
    /// Adds the scanned account to the list instead of switching to it.
    let addsAccount: Bool
    @ObservedObject var session: PlatformLoginSession
    @ObservedObject var login: PlatformQRLogin

    var body: some View {
        VStack(spacing: Theme.Spacing.section) {
            if !login.channels.isEmpty {
                Picker("扫码方式", selection: $login.channel) {
                    ForEach(login.channels) { Text($0.name).tag(Optional($0)) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .disabled(session.isSaving)
                .onChange(of: login.channel) { _ in session.requestNewCode(addsAccount: addsAccount) }
            }
            Text(login.prompt)
                .font(Theme.Typography.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            LoginQRCodeFrame(image: login.image) { EmptyView() }
            Text(login.status).font(Theme.Typography.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            #if os(iOS)
            if let hint = login.singleDeviceHint {
                Text(hint)
                    .font(Theme.Typography.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Layout.contentInset)
            }
            #endif
            Button("刷新二维码") { session.requestNewCode(addsAccount: addsAccount) }
                .buttonStyle(.plain).font(Theme.Typography.caption).foregroundStyle(Theme.accent)
                .disabled(session.isSaving)
        }
        .onAppear { session.start(addsAccount: addsAccount) }
        .qrLoginLifecycle(isPending: login.watchesForeground) { session.start(addsAccount: addsAccount) }
        .sheet(isPresented: Binding(get: { login.verification != nil }, set: { if !$0 { login.cancelVerification() } })) {
            login.verification
        }
    }
}
