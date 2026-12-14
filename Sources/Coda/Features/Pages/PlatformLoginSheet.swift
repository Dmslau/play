import SwiftUI

/// Coda's sign-in page for any platform: a QR code to scan, a phone number with
/// a texted code, or the platform's own web page, whichever it offers. The
/// platform's `PlatformQRLogin` does the talking; this page only shows it. The
/// sign-in itself lives in `PlatformLoginSession`, because this view may be
/// rebuilt on every app switch.
struct PlatformLoginSheet: View {
    /// Adds the new account to the list instead of switching to it.
    let addsAccount: Bool
    @ObservedObject var session: PlatformLoginSession
    @ObservedObject var login: PlatformQRLogin

    var body: some View {
        VStack(spacing: Theme.Spacing.section) {
            if login.methods.count > 1 {
                Picker("登录方式", selection: Binding(get: { login.method }, set: { session.select($0, addsAccount: addsAccount) })) {
                    ForEach(login.methods) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal)
                .disabled(session.isSaving)
            }
            switch login.method {
            case .qr: code
            case .sms: PhoneLoginForm(addsAccount: addsAccount, session: session, login: login)
            case .web: web
            }
        }
        .onAppear { session.start(addsAccount: addsAccount) }
        .qrLoginLifecycle(isPending: login.method == .qr && login.watchesForeground) { session.start(addsAccount: addsAccount) }
        .sheet(isPresented: Binding(get: { login.verification != nil }, set: { if !$0 { login.cancelVerification() } })) {
            login.verification
        }
    }

    @ViewBuilder
    private var code: some View {
        if !login.channels.isEmpty {
            Picker("扫码方式", selection: $login.channel) {
                ForEach(login.channels) { Text($0.name).tag(Optional($0)) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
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

    private var web: some View {
        VStack(spacing: Theme.Spacing.component) {
            Image(systemName: "globe")
                .font(.system(size: 34)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("在平台的官方网页中登录，完成后会自动回到这里。密码只提交给平台，Coda 只保存登录凭证。")
                .font(Theme.Typography.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            LoginMessage(text: login.message)
            LoginSubmitButton(title: "打开登录网页", isBusy: session.activity != nil || session.isSaving, isEnabled: true) {
                session.signInOnWeb(addsAccount: addsAccount)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}

private struct PhoneLoginForm: View {
    let addsAccount: Bool
    @ObservedObject var session: PlatformLoginSession
    @ObservedObject var login: PlatformQRLogin
    @FocusState private var focus: Field?

    private enum Field { case phone, code }

    private var isBusy: Bool { session.activity != nil || session.isSaving }
    private var hasPhone: Bool { PlatformQRLogin.mainlandPhone(login.phone) != nil }

    var body: some View {
        VStack(spacing: Theme.Spacing.component) {
            HStack(spacing: Theme.Spacing.small) {
                Text(verbatim: "+86").font(Theme.Typography.body.weight(.medium)).foregroundStyle(.secondary)
                TextField("手机号", text: $login.phone)
                    .textFieldStyle(.plain).font(Theme.Typography.body)
                    .focused($focus, equals: .phone)
                    #if os(iOS)
                    .keyboardType(.phonePad).textContentType(.telephoneNumber)
                    #endif
            }
            .loginFieldChrome()
            HStack(spacing: Theme.Spacing.small) {
                TextField("验证码", text: $login.smsCode)
                    .textFieldStyle(.plain).font(Theme.Typography.body)
                    .focused($focus, equals: .code)
                    .onSubmit { submit() }
                    #if os(iOS)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    #endif
                // Recomputed every second, so it keeps time while the app was away.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    sendButton(wait: login.resendDate.map { Int($0.timeIntervalSince(context.date).rounded(.up)) } ?? 0)
                }
            }
            .loginFieldChrome()
            if login.codeSent, login.message == nil {
                Text("验证码已发送").font(Theme.Typography.caption).foregroundStyle(.secondary)
            }
            LoginMessage(text: login.message)
            LoginSubmitButton(title: "登录", isBusy: session.activity == .signingIn || session.isSaving,
                              isEnabled: !isBusy && hasPhone && PlatformQRLogin.smsCode(login.smsCode) != nil, action: submit)
            Text("仅支持大陆手机号。平台可能要求先完成安全验证；收不到验证码时请改用扫码登录。")
                .font(Theme.Typography.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func submit() {
        focus = nil
        session.signInWithSms(addsAccount: addsAccount)
    }

    private func sendButton(wait: Int) -> some View {
        let enabled = !isBusy && hasPhone && wait <= 0
        return Button {
            focus = .code
            session.sendSmsCode()
        } label: {
            Group {
                if session.activity == .sendingCode {
                    ProgressView().controlSize(.small)
                } else if wait > 0 {
                    Text("\(wait) 秒后重发").monospacedDigit()
                } else {
                    Text("获取验证码")
                }
            }
            .font(Theme.Typography.body.weight(.medium))
            .foregroundStyle(enabled ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
            .frame(minHeight: Theme.Layout.controlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

private struct LoginMessage: View {
    let text: String?
    var body: some View {
        if let text {
            Text(text)
                .font(Theme.Typography.caption).foregroundStyle(Theme.accent).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct LoginSubmitButton: View {
    let title: LocalizedStringKey
    let isBusy: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isBusy { ProgressView().controlSize(.small) } else { Text(title) }
            }
            .font(Theme.Typography.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: Theme.Layout.controlHeight)
            .background(Capsule().fill(isEnabled && !isBusy ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Color.secondary.opacity(0.25))))
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(!isEnabled || isBusy)
    }
}

private extension View {
    func loginFieldChrome() -> some View {
        frame(minHeight: Theme.Layout.controlHeight)
            .padding(.horizontal, Theme.Spacing.component)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.06), lineWidth: 1))
    }
}
