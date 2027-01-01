import SwiftUI
import WebKit

/// 挂在主窗口根部的 Spotify 网页宿主。网页播放器必须一直留在窗口层级里：
/// 离开设置页后如果被移出层级，后台的声音可能被系统停掉。需要登录或手动操作时，
/// 同一份网页切到全屏展示，关闭后缩回 1pt 角标继续在后台播放。
struct SpotifyWebStageModifier: ViewModifier {
    @ObservedObject private var spotify = SpotifyWebPlayer.shared

    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            if spotify.isActive {
                SpotifyWebStage()
            }
        }
    }
}

struct SpotifyWebStage: View {
    @ObservedObject private var spotify = SpotifyWebPlayer.shared

    var body: some View {
        ZStack(alignment: .topLeading) {
            if spotify.isPresented {
                backdrop.ignoresSafeArea()
            }
            if let webView = spotify.webView {
                // 收起时也要保持完整尺寸（桌面版 1280×800、手机版 390×844）：缩成 1pt 会让页面
                // 按 1pt 宽排版，按钮量不到尺寸、DOM 点击就找不到播放键。透明（0.001）只是看不见，布局照常。
                PluginWebBrowser(webView: webView)
                    .frame(maxWidth: spotify.isPresented ? .infinity : spotify.hiddenWidth,
                           maxHeight: spotify.isPresented ? .infinity : spotify.hiddenHeight)
                    .opacity(spotify.isPresented ? 1 : 0.001)
                    .allowsHitTesting(spotify.isPresented)
                    .accessibilityHidden(!spotify.isPresented)
                    .clipped()
            }
            if spotify.isPresented {
                header
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(spotify.isPresented)
    }

    private var backdrop: some View {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button("完成") { spotify.dismiss() }
                .font(.callout.weight(.semibold))
            Spacer()
            Text(spotify.isLoggedIn ? "Spotify 网页 · 已登录" : "Spotify 网页 · 未登录")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button("刷新") { spotify.reload() }
                .font(.callout)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}
