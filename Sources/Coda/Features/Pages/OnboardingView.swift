import SwiftUI

/// First-launch guide in one sheet: the disclaimer, then platform sign-in.
/// `steps` holds only what this user still needs (see `FirstLaunchOnboarding`).
struct OnboardingView: View {
    enum Step: Hashable { case disclaimer, signIn }

    var steps: [Step] = [.disclaimer, .signIn]
    /// Called when the disclaimer is accepted, before moving on.
    var onAcceptDisclaimer: () -> Void = {}
    /// Quits the app on first launch.
    var onDeclineDisclaimer: (() -> Void)? = nil
    var onFinish: () -> Void
    /// The step and the sign-in belong to the presenter: iOS rebuilds the
    /// sheet's content when the app comes back from another app.
    @Binding var index: Int
    @ObservedObject var login: PlatformLoginSession

    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var manager = MusicAccountManager.shared

    private var current: Step { steps.indices.contains(index) ? steps[index] : .signIn }

    var body: some View {
        VStack(spacing: 0) {
            if steps.count > 1 {
                HStack(spacing: 6) {
                    ForEach(steps.indices, id: \.self) { i in
                        Capsule()
                            .fill(i == index ? Theme.accent : Color.secondary.opacity(0.3))
                            .frame(width: i == index ? 18 : 6, height: 6)
                    }
                }
                .padding(.top, 14)
                .animation(.spring(duration: 0.3), value: index)
                .accessibilityElement()
                .accessibilityLabel("第 \(index + 1) 步，共 \(steps.count) 步")
            }
            ZStack {
                switch current {
                case .disclaimer:
                    DisclaimerView(onAgree: {
                        onAcceptDisclaimer()
                        advance()
                    }, onDecline: onDeclineDisclaimer)
                    .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading)).combined(with: .opacity))
                case .signIn:
                    signInPage
                        .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading)).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        #if os(macOS)
        .frame(width: 480, height: 640)
        #endif
        .interactiveDismissDisabled()
        // Signing in activates the new account; the guide is done.
        .onChange(of: account.isLoggedIn) { loggedIn in
            guard loggedIn, current == .signIn else { return }
            onFinish()
        }
    }

    private func advance() {
        if index + 1 < steps.count {
            withAnimation(.spring(duration: 0.4)) { index += 1 }
        } else {
            onFinish()
        }
    }

    /// The same platform switcher and QR as the login sheet, inline under the welcome.
    private var signInPage: some View {
        ScrollView {
            VStack(spacing: 0) {
                appIcon
                    .resizable()
                    .scaledToFit()
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                    .accessibilityHidden(true)
                Text("欢迎使用 Coda")
                    .font(.system(size: 26, weight: .bold))
                    .padding(.top, 14)
                Text("登录音乐平台账号，集中管理各平台的歌单与收藏，获取每日推荐和个性化歌单。之后可在设置中添加更多账号并随时切换。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .padding(.horizontal, 8)

                // Adds the scanned account; signing in flips isLoggedIn, which finishes the guide.
                PlatformLoginPanel(initialProvider: MusicProvider.allCases.first ?? .netease, addsAccount: true,
                                   session: login)
                    .frame(maxWidth: 340)
                    .padding(.top, 20)
                    .disabled(manager.isSwitching)

                Button("稍后再说", action: onFinish)
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 20)
                    .disabled(login.isSaving)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
        }
    }

    private var appIcon: Image {
        #if os(macOS)
        Image(nsImage: NSApplication.shared.applicationIconImage)
        #else
        Image("CodaLogo")
        #endif
    }
}

/// Presents the first-launch guide: the disclaimer until its current version is
/// accepted (every user), and the sign-in step only for users without any account.
struct FirstLaunchOnboarding: ViewModifier {
    // Shared instance: on iOS this modifier sits outside the window's environmentObject injection.
    @ObservedObject private var account = AccountStore.shared
    @AppStorage("onboarding.completed") private var completed = false
    @AppStorage(Disclaimer.acceptedVersionKey) private var acceptedDisclaimer = 0
    @State private var steps: [OnboardingView.Step] = []
    @State private var isPresented = false
    @State private var stepIndex = 0
    @StateObject private var login = PlatformLoginSession()

    func body(content: Content) -> some View {
        content
            .task {
                guard !CodaPaths.isOfflineUITest else { return }
                // Existing users (saved accounts or an active session) skip the sign-in step.
                if !completed, account.hasAuthCookie || !MusicAccountManager.shared.accounts.isEmpty {
                    completed = true
                }
                var pending: [OnboardingView.Step] = []
                if acceptedDisclaimer < Disclaimer.version { pending.append(.disclaimer) }
                if !completed { pending.append(.signIn) }
                steps = pending
                isPresented = !pending.isEmpty
            }
            .sheet(isPresented: $isPresented, onDismiss: { login.end() }) {
                OnboardingView(steps: steps,
                               onAcceptDisclaimer: { acceptedDisclaimer = Disclaimer.version },
                               onDeclineDisclaimer: declineHandler,
                               onFinish: finish, index: $stepIndex, login: login)
                    .environmentObject(account)
            }
            .onChange(of: login.isFinished) { if $0 { finish() } }
    }

    private func finish() {
        completed = true
        isPresented = false
    }

    /// Declining quits. iOS has no public quit API: return to the Home Screen
    /// first (the system suspend animation), then exit. The disclaimer stays
    /// unaccepted, so it is shown again on next launch.
    private var declineHandler: (() -> Void)? {
        #if os(macOS)
        return { NSApplication.shared.terminate(nil) }
        #else
        return {
            UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { exit(0) }
        }
        #endif
    }
}
