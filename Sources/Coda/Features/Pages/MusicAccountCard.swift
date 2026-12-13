import SwiftUI

/// A checkmark while the account is enabled, a bar while it is off.
struct MusicAccountCardSwitchMark: View {
    let isOn: Bool
    var size: CGFloat = 24

    var body: some View {
        Image(systemName: isOn ? "checkmark" : "minus")
            .font(.system(size: size * 0.46, weight: .bold))
            .foregroundStyle(isOn ? Theme.accent : .white)
            .frame(width: size, height: size)
            .background(isOn ? Color.white : .black.opacity(0.2), in: Circle())
            .accessibilityHidden(true)
    }
}

/// The background of the account cards in settings and the sidebar's switcher.
struct MusicAccountCardBackground: View {
    enum Style {
        /// The platform's flowing mix artwork.
        case flowing(MusicProvider)
        /// A muted, still version for platforms without an account.
        case muted(MusicProvider)
    }

    let style: Style
    let size: CGSize

    var body: some View {
        switch style {
        case .flowing(let provider):
            FlowingMixArtwork(provider: provider, variant: 0, size: size)
        case .muted(let provider):
            LinearGradient(colors: [provider.palette[1], provider.palette[2]], startPoint: .top, endPoint: .bottom)
                .saturation(0.22)
                .overlay(Color.black.opacity(0.18))
        }
    }

}
