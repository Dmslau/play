import SwiftUI

/// What the account list shows for one account or signed-out platform.
struct AccountCardIdentity {
    let provider: MusicProvider
    let isGuest: Bool
    let nickname: String
    let avatarURL: String?
    let validity: MusicAccountValidity
    let membership: String?
    let isMember: Bool
    var title: String { provider.name }

    static func guest(_ provider: MusicProvider) -> AccountCardIdentity {
        AccountCardIdentity(provider: provider, isGuest: true, nickname: "", avatarURL: nil,
                        validity: .unknown, membership: nil, isMember: false)
    }

    @MainActor init(_ item: MusicAccount) {
        let manager = MusicAccountManager.shared
        self.init(provider: item.provider, isGuest: false, nickname: item.nickname, avatarURL: item.avatarURL,
                  validity: manager.validity(for: item), membership: manager.membershipTitle(for: item),
                  isMember: item.membership?.membership.isMember == true)
    }

    init(provider: MusicProvider, isGuest: Bool, nickname: String, avatarURL: String?,
         validity: MusicAccountValidity, membership: String?, isMember: Bool) {
        self.provider = provider
        self.isGuest = isGuest
        self.nickname = nickname
        self.avatarURL = avatarURL
        self.validity = validity
        self.membership = membership
        self.isMember = isMember
    }

    var accessibilityText: String {
        if isGuest { return "\(provider.name)，未登录" }
        return [provider.name, nickname, validity.rawValue, membership].compactMap { $0 }.joined(separator: "，")
    }
}

/// An account or signed-out platform as a horizontal card: the sidebar
/// switcher and settings account management both list these.
struct SwitcherCard: View {
    let identity: AccountCardIdentity
    let isOn: Bool
    /// Shows a reorder grip in place of the on/off mark.
    var isReordering = false

    private static let avatarSize: CGFloat = 40

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    private var background: MusicAccountCardBackground.Style {
        isOn ? .flowing(identity.provider) : .muted(identity.provider)
    }

    var body: some View {
        HStack(spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    PlatformMark(provider: identity.provider, size: 16)
                    Text(identity.title).font(.system(size: 14, weight: .bold)).lineLimit(1)
                }
                HStack(spacing: 5) {
                    if !identity.isGuest {
                        // The white rim keeps the dot readable on any platform's color.
                        AccountValidityBadge(status: identity.validity)
                            .padding(2)
                            .background(.white, in: Circle())
                    }
                    Text(subtitle).font(.system(size: 12)).opacity(0.95).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if isReordering {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)
            } else {
                MusicAccountCardSwitchMark(isOn: isOn, size: 22)
            }
        }
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
        .padding(.horizontal, Theme.Spacing.control)
        .frame(maxWidth: .infinity, minHeight: 60)
        .foregroundStyle(.white)
        .background {
            GeometryReader { MusicAccountCardBackground(style: background, size: $0.size) }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
        .contentShape(shape)
    }

    private var subtitle: String {
        if identity.isGuest { return String(localized: "未登录") }
        return [identity.nickname, identity.membership].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var avatar: some View {
        if identity.isGuest {
            ZStack {
                Circle().fill(.white.opacity(0.15))
                Circle().strokeBorder(.white.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                Image(systemName: "person.fill").font(.system(size: 17)).opacity(0.85)
            }
            .frame(width: Self.avatarSize, height: Self.avatarSize)
        } else {
            CachedAsyncImage(url: identity.avatarURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }) {
                ZStack {
                    Circle().fill(.white.opacity(0.25))
                    Text(String(identity.nickname.prefix(1))).font(.system(size: 16, weight: .semibold))
                }
            }
            .frame(width: Self.avatarSize, height: Self.avatarSize)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1.5))
        }
    }
}

struct SwitcherCardButtonStyle: ButtonStyle {
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(reduceMotion ? 1 : configuration.isPressed ? 0.98 : isHovered ? 1.015 : 1)
            .animation(AppAnimation.spring, value: isHovered)
            .animation(AppAnimation.spring, value: configuration.isPressed)
            .scrollAwareHover { isHovered = $0 }
    }
}

/// One card in the account lists: a saved account, or a platform without one.
enum AccountCardEntry: Identifiable, Equatable {
    case account(MusicAccount)
    case guest(MusicProvider)

    var id: String {
        switch self {
        case .account(let item): return item.id
        case .guest(let provider): return "guest:\(provider.rawValue)"
        }
    }

    var provider: MusicProvider {
        switch self {
        case .account(let item): return item.provider
        case .guest(let provider): return provider
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    /// Every platform in the user's order: its saved accounts, or a guest card.
    @MainActor static var all: [AccountCardEntry] {
        let accounts = MusicAccountManager.shared.accounts
        return AggregateMode.shared.order.flatMap { provider -> [AccountCardEntry] in
            let owned = accounts.filter { $0.provider == provider }
            return owned.isEmpty ? [.guest(provider)] : owned.map(AccountCardEntry.account)
        }
    }
}
