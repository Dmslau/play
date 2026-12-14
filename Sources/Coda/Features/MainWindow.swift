import Combine
import SwiftUI

@MainActor
private final class MainWindowAccountSession: ObservableObject {
    static let shared = MainWindowAccountSession()
    @Published private(set) var sessionRevision: UUID

    private init() {
        let account = AccountStore.shared
        sessionRevision = account.sessionRevision
        account.$sessionRevision.removeDuplicates().assign(to: &$sessionRevision)
    }
}

@MainActor
private final class MainWindowSettingsState: ObservableObject {
    static let shared = MainWindowSettingsState()
    @Published private(set) var wideCoverFlowEnabled: Bool
    @Published private(set) var showDesktopLyrics: Bool
    @Published private(set) var showMainWindowAmbientBackground: Bool
    @Published private(set) var appearance: AppAppearance

    private init() {
        let settings = SettingsManager.shared
        wideCoverFlowEnabled = settings.wideCoverFlowEnabled
        showDesktopLyrics = settings.showDesktopLyrics
        showMainWindowAmbientBackground = settings.showMainWindowAmbientBackground
        appearance = settings.appearance
        settings.$wideCoverFlowEnabled.removeDuplicates().assign(to: &$wideCoverFlowEnabled)
        settings.$showDesktopLyrics.removeDuplicates().assign(to: &$showDesktopLyrics)
        settings.$showMainWindowAmbientBackground.removeDuplicates().assign(to: &$showMainWindowAmbientBackground)
        settings.$appearance.removeDuplicates().assign(to: &$appearance)
    }
}

/// How a tab page moves aside: on Mac it fades in place, the page coming in drawn above
/// the one going; on iPhone and iPad it is pushed a full width to the side it lies on.
private struct TabPageSwitch: ViewModifier {
    let isShown: Bool
    let side: CGFloat
    let width: CGFloat

    func body(content: Content) -> some View {
        if AppAnimation.PageSwitch.fades {
            content.opacity(isShown ? 1 : 0)
        } else {
            content.offset(x: isShown ? 0 : side * width)
        }
    }
}

private struct MainWindowAmbientLayer: View {
    @ObservedObject var artworkStore: NowPlayingArtworkStore
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        if settings.showMainWindowAmbientBackground {
            MainWindowAmbientBackground(
                colors: artworkStore.colors,
                intensity: settings.mainWindowAmbientBackgroundIntensity
            )
            .ignoresSafeArea()
        }
    }
}

struct MainWindow: View {
    private let externalPath: Binding<[Destination]>?
#if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @State private var destinationAfterPlayerDismissal: Destination?
    @State private var isFullScreen = false
#endif
    @State private var destinationRouter = DestinationRouter()
    @State private var loginRouter = ActionRouter()
    @State private var popRouters: [IOSTab: ActionRouter] = [.home: ActionRouter(), .search: ActionRouter(), .library: ActionRouter()]
    @State private var tabVisibility: [IOSTab: TabVisibility] = [.home: TabVisibility(), .search: TabVisibility(), .library: TabVisibility()]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.nowPlayingTransitionNamespace) private var compactPlayerNamespace
    @Environment(\.iPadChrome) private var iPadChrome
    @Environment(\.legacyIPadSystemInsets) private var legacySystemInsets
    @Environment(\.legacyIPadKeyboardOverlap) private var legacyKeyboardOverlap
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    // App-switcher snapshots can temporarily propose a compact size class.
    // Real foreground multitasking changes must still adapt normally.
    @State private var activeSizeClass: UserInterfaceSizeClass?
    @StateObject private var scrollPositions = SceneScrollPositionStore()
    @State private var viewportSize = SceneViewportSize()
    @State private var legacyPageBackground: Color?
    #endif
    // Observe only the chrome flags on both macOS and iOS. Every other PlayerService
    // change (queue, buffering, lyrics, quality) would otherwise re-render the window
    // and re-diff the whole hosted navigation tree (and 4 UIHostingControllers on iPadOS 16-25).
    @ObservedObject private var playerChrome = PlayerChromeState.shared
    private var player: PlayerService { PlayerService.shared }
    @ObservedObject private var accountSession = MainWindowAccountSession.shared
    @ObservedObject private var windowSettings = MainWindowSettingsState.shared
    @ObservedObject private var collectionsPage = CollectionsPage.shared
    private var account: AccountStore { AccountStore.shared }
    private var settings: SettingsManager { SettingsManager.shared }

    #if os(macOS)
    // Reference type stored in @State so artwork/color updates do not invalidate
    // MainWindow's three-tab navigation hierarchy; only MainWindowAmbientLayer
    // and NowPlayingView observe it directly.
    @State private var artworkStore = NowPlayingArtworkStore()
    @State private var browsingViewportSize: CGSize?
    #else
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif

    @State private var compactWindowLayout = false
    @State private var selectedTab: IOSTab = .home
    @State private var pagerTab: IOSTab = .home
    @State private var leavingTab: IOSTab?
    @State private var leavingTabCoveredByCoverFlow = false
    @State private var slideCount = 0
    @State private var homePath: [Destination] = []
    @State private var searchPath: [Destination] = []
    @State private var libraryPath: [Destination] = []
    @State private var searchFocusRequested = false
    @State private var showLogin = false
    @State private var coverFlowAnimatesSlide = true
    @State private var mainColumnGeometry = MainColumnGeometry()

    init(path: Binding<[Destination]>? = nil) {
        externalPath = path
    }

    private var activePath: [Destination] {
        get { binding(for: selectedTab).wrappedValue }
        nonmutating set { binding(for: selectedTab).wrappedValue = newValue }
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        switch tab {
        case .home: return $homePath
        case .search: return $searchPath
        case .library: return $libraryPath
        }
    }

    private static func order(of tab: IOSTab) -> Int {
        IOSTab.barItems.firstIndex { $0.tab == tab } ?? 0
    }

    private var compactTabSelection: Binding<IOSTab> {
        Binding(get: { selectedTab }, set: { tab in
            guard tab != selectedTab else { return }
            slide(forward: Self.order(of: tab) > Self.order(of: selectedTab)) {
                selectedTab = tab
            }
        })
    }

    private var wideCoverFlowPage: CoverFlowOverlay.Page? {
        CoverFlowOverlay.Page(tab: selectedTab, path: activePath)
    }

    private var canToggleCoverFlow: Bool {
        !compactWindowLayout && CoverFlowOverlay.Page.isAvailable(
            tab: selectedTab, path: activePath, collectionsTab: collectionsPage.tab
        )
    }

    private var showsCoverFlow: Bool {
        !compactWindowLayout && windowSettings.wideCoverFlowEnabled && wideCoverFlowPage != nil
    }

    private var isCoverFlowUp: Bool {
        showsCoverFlow && CoverFlowOverlay.Page.isAvailable(
            tab: selectedTab, path: activePath, collectionsTab: collectionsPage.tab
        )
    }

    private var hidesSelectedTabBehindCoverFlow: Bool {
        isCoverFlowUp && coverFlowAnimatesSlide
    }

    private var isSongListCoverFlowPage: Bool {
        if case .songs = wideCoverFlowPage { return true }
        return false
    }

    private var isShowingSettings: Bool {
        activePath.last == .sidebar(.settings)
    }

    private var compactBottomChromeHeight: CGFloat {
        let metrics = Theme.Layout.FloatingChrome.self
        return metrics.fullChromeClearance - metrics.extraPadding
    }

    private var wideBottomChromeHeight: CGFloat {
        LandscapeChromeBar.height + LandscapeChromeBar.bottomInset
    }

    var body: some View {
        stageWithLifecycle
            .onChange(of: accountSession.sessionRevision) { _ in
                homePath = []
                searchPath = []
                libraryPath = []
                selectedTab = .home
                pagerTab = .home
            }
            .onChange(of: windowSettings.showDesktopLyrics) { _ in
                DesktopLyricsController.shared.sync(with: windowSettings.showDesktopLyrics)
            }
            #if os(macOS)
            .onChange(of: windowSettings.showMainWindowAmbientBackground) { _ in
                artworkStore.setArtworkNeeded(needsCurrentArtwork)
            }
            // Warm the cover as soon as a track loads: the now-playing page only
            // slides in smoothly when the artwork is already in memory.
            .onChange(of: playerChrome.hasCurrentTrack) { _ in
                artworkStore.setArtworkNeeded(needsCurrentArtwork)
            }
            .onChange(of: playerChrome.showNowPlaying) { _ in
                artworkStore.setArtworkNeeded(needsCurrentArtwork)
            }
            #endif
            .loginSheet(isPresented: $showLogin)
            .modifier(FirstLaunchOnboarding())
            #if os(macOS)
            // iOS presents Now Playing exclusively in IOSMainWindow. Adding it
            // here as well leaves a second player visible behind a dragged cover.
            .overlay {
                // Preserve the surface across Dock and Mission Control transitions.
                // Animation leaves observe visibility themselves; the navigation
                // and hosting trees must not rebuild when occlusion changes.
                let resolvedScheme = windowSettings.appearance.colorScheme ?? colorScheme
                DesktopNowPlayingPresentation(isPresented: $playerChrome.showNowPlaying,
                    contentScheme: resolvedScheme,
                    onDismissed: {
                        if let destination = destinationAfterPlayerDismissal {
                            destinationAfterPlayerDismissal = nil
                            navigate(to: destination)
                        }
                    }) {
                    NowPlayingView(onOpenDestination: openDestination,
                        backgroundColorScheme: resolvedScheme)
                        .environmentObject(artworkStore)
                        .background(ArrowCursorOverride())
                        .modifier(ToastOverlay(topPadding: 12))
                }
                .ignoresSafeArea(.container)
            }
            // iOS shows toasts once, from IOSMainWindow, which embeds this view.
            .modifier(ToastOverlay(enabled: !playerChrome.showNowPlaying, topPadding: 12))
            #endif
    }

    private var stageWithLifecycle: some View {
        Group {
            #if os(iOS)
            GeometryReader { viewport in
                let size = viewportSize.resolved(viewport.size, active: scenePhase == .active)
                responsiveRoot(size: size, safeAreaInsets: viewport.safeAreaInsets)
                    .environment(\.sceneScrollStore, scrollPositions)
                    .environment(\.horizontalSizeClass,
                        UIDevice.current.userInterfaceIdiom == .pad ? (compactWindowLayout ? .compact : .regular) :
                            (scenePhase == .active ? horizontalSizeClass : (activeSizeClass ?? horizontalSizeClass)))
                    .frame(width: size.width, height: size.height)
                    .onAppear {
                        if scenePhase == .active {
                            compactWindowLayout = viewport.size.width < WindowLayout.compactWidth
                            activeSizeClass = horizontalSizeClass
                        }
                        viewportSize.record(viewport.size, active: scenePhase == .active)
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: size)))
                    }
                    .onChange(of: horizontalSizeClass) { sizeClass in
                        if scenePhase == .active { activeSizeClass = sizeClass }
                    }
                    .onChange(of: viewport.size) { next in
                        if scenePhase == .active {
                            compactWindowLayout = WindowLayout.resolveCompact(width: next.width, current: compactWindowLayout)
                            mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: next)))
                        }
                        viewportSize.record(next, active: scenePhase == .active)
                    }
                    .onChange(of: scenePhase) { phase in
                        viewportSize.record(viewport.size, active: phase == .active)
                        if phase == .active {
                            compactWindowLayout = viewport.size.width < WindowLayout.compactWidth
                            activeSizeClass = horizontalSizeClass
                            mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: viewport.size)))
                        }
                    }
            }
            #else
            GeometryReader { viewport in
                // The opaque player covers browsing content. Keep that content's
                // layout stable during live resize instead of reflowing both pages.
                let browsingSize = player.showNowPlaying ? (browsingViewportSize ?? viewport.size) : viewport.size
                responsiveRoot(size: browsingSize, safeAreaInsets: viewport.safeAreaInsets)
                    .frame(width: browsingSize.width, height: browsingSize.height, alignment: .topLeading)
                    .clipped()
                    .onAppear {
                        browsingViewportSize = viewport.size
                        compactWindowLayout = viewport.size.width < WindowLayout.compactWidth
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: viewport.size)))
                    }
                    .onChange(of: viewport.size) { next in
                        guard !player.showNowPlaying else { return }
                        browsingViewportSize = next
                        compactWindowLayout = WindowLayout.resolveCompact(width: next.width, current: compactWindowLayout)
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: next)))
                    }
                    .onChange(of: player.showNowPlaying) { _ in
                        browsingViewportSize = viewport.size
                        compactWindowLayout = WindowLayout.resolveCompact(width: viewport.size.width, current: compactWindowLayout)
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: viewport.size)))
                    }
            }
            // The wide canvas extends under the hidden titlebar. The
            // resize-stabilizing frame must receive that full height as well;
            // otherwise its clip cuts off the child's safe-area extension.
            .ignoresSafeArea(.container, edges: compactWindowLayout ? [] : .top)
            #endif
        }
        #if os(iOS)
        .backgroundPreferenceValue(AppPageBackgroundKey.self) { color in
            (color ?? Theme.LikedMusic.background(colorScheme))
                .ignoresSafeArea(.container)
        }
        #endif
        .coordinateSpace(name: "mainWindow")
        #if os(macOS)
        .background(MainWindowConfigurator(showsNowPlaying: player.showNowPlaying,
                                           onFullScreenChange: { isFullScreen = $0 }))
        #endif
        .playerChrome(geometry: mainColumnGeometry)
        .environment(\.compactWindowLayout, compactWindowLayout)
        #if os(macOS)
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openDestination(.downloaded) }))
        .modifier(MeteredDownloadAlert())
        .modifier(AddToPlaylistPresentation())
        #endif
        .environment(\.openLogin, loginRouter.action { showLogin = true })
        .environment(\.openDestination, destinationRouter.action(openDestination))
        #if os(macOS)
        .modifier(PlaybackLifecycle())
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .showDownloadedMusic)) { _ in
            openDestination(.downloaded)
        }
        .onReceive(NotificationCenter.default.publisher(for: .showSettings)) { _ in
            player.showNowPlaying = false
            openSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleCoverFlow)) { _ in
            guard canToggleCoverFlow else { return }
            toggleCoverFlow()
        }
        .onChange(of: externalPath?.wrappedValue ?? []) { pending in
            guard let externalPath, !pending.isEmpty else { return }
            let items = pending
            externalPath.wrappedValue = []
            for item in items { navigate(to: item) }
        }
        #if os(macOS)
        .environmentObject(artworkStore)
        #endif
        .task {
#if os(macOS)
            // Keep this action in the app delegate: when the user closes the
            // last WindowGroup window, there is no view left to receive a
            // Dock reopen event directly.
            AppDelegate.shared?.openMainWindow = { openWindow(id: "main") }
            artworkStore.setArtworkNeeded(needsCurrentArtwork)
#endif
            Task { await PlatformCatalogStore.shared.prepareCatalog() }
            DesktopLyricsController.shared.sync(with: windowSettings.showDesktopLyrics)
            await DownloadManager.shared.start()
            if CodaPaths.isOfflineUITest {
                selectedTab = .library
                pagerTab = .library
                libraryPath = [.downloaded]
            }
            await account.bootstrap()
        }
        .modifier(PluginInterfaceHost())
    }

    // MARK: - Responsive shell

    @ViewBuilder
    private func responsiveRoot(size: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        #if os(iOS)
        if iPadChrome == .legacy {
            let topInset = legacySystemInsets.top + 8
            let bottomOffset = compactWindowLayout ? legacyKeyboardOverlap : (legacySystemInsets.bottom + legacyKeyboardOverlap)
            let bottomHeight = compactWindowLayout ? compactBottomChromeHeight : wideBottomChromeHeight
            WideChromeHost(
                showsTopChrome: !compactWindowLayout,
                topInset: topInset,
                sideInset: 20,
                bottomHeight: bottomHeight,
                bottomOffset: bottomOffset,
                onPageBackgroundChange: { legacyPageBackground = $0 }
            ) {
                browsingStage(size: size, topTitleInset: topInset, bottomCoverFlowInset: wideBottomChromeHeight + legacySystemInsets.bottom)
                    .padding(.bottom, compactWindowLayout ? legacyKeyboardOverlap : 0)
            } topLeading: {
                WideTopChromeLeading(canGoBack: !activePath.isEmpty, onBack: goBack)
            } topTrailing: {
                WideTopChromeTrailing(
                    canToggleCoverFlow: canToggleCoverFlow,
                    isCoverFlowEnabled: windowSettings.wideCoverFlowEnabled,
                    isSongListPage: isSongListCoverFlowPage,
                    showsSettingsButton: !isShowingSettings,
                    onToggleCoverFlow: toggleCoverFlow,
                    onOpenSettings: openSettings
                )
            } bottom: {
                if compactWindowLayout {
                    compactBottomChrome
                } else {
                    wideBottomBar(bottomInset: LandscapeChromeBar.bottomInset)
                }
            }
            .preference(key: AppPageBackgroundKey.self, value: legacyPageBackground)
        } else {
            let topInset: CGFloat = 8
            ZStack {
                browsingStage(size: size, topTitleInset: safeAreaInsets.top + topInset,
                              bottomCoverFlowInset: wideBottomChromeHeight + safeAreaInsets.bottom)
                if !compactWindowLayout {
                    wideFloatingOverlays(topInset: topInset, leadingInset: 20, trailingInset: 20,
                                         bottomInset: LandscapeChromeBar.bottomInset)
                } else {
                    compactBottomChrome
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .zIndex(1)
                }
            }
        }
        #else
        let topInset: CGFloat = isFullScreen ? 12 : 6
        let leadingInset: CGFloat = isFullScreen ? 20 : 84
        ZStack {
            browsingStage(size: size, topTitleInset: topInset, bottomCoverFlowInset: wideBottomChromeHeight)
            if !compactWindowLayout {
                wideFloatingOverlays(topInset: topInset, leadingInset: leadingInset, trailingInset: 20,
                                     bottomInset: LandscapeChromeBar.bottomInset)
            } else {
                compactBottomChrome
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .zIndex(1)
            }
        }
        .background(Theme.LikedMusic.background(colorScheme))
        #endif
    }

    private func wideFloatingOverlays(topInset: CGFloat, leadingInset: CGFloat, trailingInset: CGFloat, bottomInset: CGFloat) -> some View {
        ZStack {
            WideTopChromeBar(
                canGoBack: !activePath.isEmpty,
                canToggleCoverFlow: canToggleCoverFlow,
                isCoverFlowEnabled: windowSettings.wideCoverFlowEnabled,
                isSongListPage: isSongListCoverFlowPage,
                showsSettingsButton: !isShowingSettings,
                topInset: topInset,
                leadingInset: leadingInset,
                trailingInset: trailingInset,
                onBack: goBack,
                onToggleCoverFlow: toggleCoverFlow,
                onOpenSettings: openSettings
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            wideBottomBar(bottomInset: bottomInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .zIndex(2)
    }

    private func wideBottomBar(bottomInset: CGFloat) -> some View {
        #if os(iOS)
        let namespace = compactPlayerNamespace
        #else
        let namespace: Namespace.ID? = nil
        #endif
        return LandscapeChromeBar(
            current: activeShortcut,
            transitionNamespace: namespace,
            usesAdaptivePlayer: true,
            horizontalInset: 20,
            verticalBottomInset: bottomInset,
            maxWidth: WindowLayout.landscapeBarMaxWidth,
            onSelect: selectLandscapeShortcut
        )
    }

    /// Kept structurally stable across wide ↔ compact width transitions so all three
    /// navigation stacks preserve their scroll positions and pushed pages during resize.
    private func browsingStage(size: CGSize, topTitleInset: CGFloat, bottomCoverFlowInset: CGFloat) -> some View {
        ZStack {
            ZStack {
                tabPage(.home, width: size.width) { HomeView() }
                tabPage(.search, width: size.width) {
                    SearchView(query: "", focusRequested: $searchFocusRequested).id(accountSession.sessionRevision)
                }
                tabPage(.library, width: size.width) { LibraryView(showLogin: $showLogin) }
            }
            // iPad pages fill their window, which already hides a tab pushed
            // aside. Clipping here would end them at the safe area and cut
            // scrolling content in a straight line under the status bar.
            #if os(macOS)
            .clipped()
            #endif
            .overlay {
                if windowSettings.showMainWindowAmbientBackground {
                    MainWindowAmbientLayer(artworkStore: artworkStore)
                }
            }

            Group {
                if showsCoverFlow, let page = wideCoverFlowPage {
                    let path = binding(for: selectedTab)
                    CoverFlowOverlay(
                        page: page,
                        previous: path.wrappedValue.isEmpty ? nil
                            : CoverFlowOverlay.Page(tab: selectedTab, path: Array(path.wrappedValue.dropLast())),
                        onBack: path.wrappedValue.isEmpty ? nil : {
                            slide(forward: false) { popWithoutAnimation(path) }
                        },
                        current: coverFlowShortcut(path: path.wrappedValue),
                        onShortcut: { shortcut in
                            applyShortcut(shortcut)
                            pagerTab = selectedTab
                        },
                        onLeaveShortcut: openShortcut,
                        pageAfter: coverFlowPage(after:),
                        requiresLandscape: false,
                        hidesSystemOverlays: false,
                        animatesEntrySlide: coverFlowAnimatesSlide,
                        topInset: topTitleInset,
                        titleHorizontalInset: 180,
                        bottomInset: bottomCoverFlowInset
                    )
                    #if os(iOS)
                    .background(CoverFlowEdgeSwipeBack(isEnabled: isCoverFlowUp && !path.wrappedValue.isEmpty,
                                                       action: goBack))
                    #endif
                    .transition(coverFlowTransition)
                }
            }
            .animation(
                coverFlowAnimatesSlide
                    ? (reduceMotion && !AppAnimation.PageSwitch.fades ? AppAnimation.standard : AppAnimation.PageSwitch.animation)
                    : (reduceMotion ? nil : .easeInOut(duration: 0.24)),
                value: showsCoverFlow
            )
        }
        #if os(macOS)
        .onExitCommand {
            guard !player.showNowPlaying, !activePath.isEmpty else { return }
            goBack()
        }
        #endif
    }

    private func tabPage<Content: View>(
        _ tab: IOSTab,
        width: CGFloat,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let isShown = pagerTab == tab
        let isVisible = isShown || leavingTab == tab
        let isContentVisible = isVisible && !(tab == selectedTab && isCoverFlowUp)
        let coveredByCoverFlow = (tab == selectedTab && hidesSelectedTabBehindCoverFlow)
            || (tab == leavingTab && leavingTabCoveredByCoverFlow)
        let isHidden = !isVisible || coveredByCoverFlow
        let safeWidth = max(width, 1)
        let slideAnimation: Animation? = leavingTab != nil && !(reduceMotion && !AppAnimation.PageSwitch.fades)
            ? AppAnimation.PageSwitch.animation : nil
        return tabStack(tab, width: safeWidth, content)
            // A constant reference: switching pages must not change the environment.
            .environment(\.tabVisibility, tabVisibility[tab])
            .onAppear { tabVisibility[tab]?.set(isContentVisible) }
            .onChange(of: isContentVisible) { tabVisibility[tab]?.set($0) }
            // Keep `.offset` directly on `tabStack`, before `.opacity`: on iOS 16 an `.opacity(0)`
            // effect layer inside `.offset` leaves the nested `NavigationStack`'s UIKit/hit-test
            // frame frozen at its initial off-screen offset after sliding into view.
            .modifier(TabPageSwitch(isShown: isShown,
                                    side: Self.order(of: tab) < Self.order(of: pagerTab) ? -1 : 1,
                                    width: safeWidth))
            .animation(slideAnimation, value: pagerTab)
            .opacity(isHidden ? 0 : 1)
            .animation(nil, value: isHidden)
            .allowsHitTesting(selectedTab == tab)
            .zIndex(isShown ? 1 : 0)
    }

    private func tabStack<Content: View>(
        _ tab: IOSTab,
        width: CGFloat,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let path = binding(for: tab)
        let scrollSection: SidebarItem = switch tab {
        case .home: .home
        case .search: .search
        case .library: .account
        }
        return NavigationStack(path: path) {
            content()
                .desktopContentClearance()
                .legacyIPadContentClearance(geometry: mainColumnGeometry)
                .nativeIPadWideTopClearance()
                #if os(iOS)
                .environment(\.sceneScrollPage, .init(section: scrollSection, path: []))
                #endif
                .playerContentInset()
                .appDestinations()
        }
        .environment(\.mainColumnGeometry, mainColumnGeometry)
        .environment(\.musicLibraryContentWidth, width)
        .environment(\.popDestination, popRouters[tab]?.action {
            guard !path.wrappedValue.isEmpty else { return }
            path.wrappedValue.removeLast()
        })
        .safeAreaInset(edge: .bottom, spacing: compactWindowLayout ? Theme.Layout.FloatingChrome.extraPadding : 0) {
            if compactWindowLayout {
                Color.clear.frame(height: compactBottomChromeHeight)
            }
        }
        #if os(iOS)
        .ignoresSafeArea(.keyboard, edges: iPadChrome == .legacy ? .bottom : [])
        .environment(\.sceneScrollPage, .init(section: scrollSection, path: []))
        .onChange(of: path.wrappedValue) { destinations in
            if !destinations.isEmpty { searchFocusRequested = false }
            dismissLegacyIPadKeyboard()
            scrollPositions.offsets = scrollPositions.offsets.filter { key, _ in
                key.page.section != scrollSection || key.page.path.isEmpty
                    || key.page.path.allSatisfy { destinations.contains($0) }
            }
        }
        #endif
    }

    private var compactBottomChrome: some View {
        VStack(spacing: Theme.Layout.FloatingChrome.barSpacing) {
            #if os(iOS)
            IOSMiniPlayerBar(presentation: .legacyOverlay, transitionNamespace: compactPlayerNamespace)
                .frame(height: Theme.Layout.FloatingChrome.miniPlayerHeight)
                .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
            #else
            IOSMiniPlayerBar(presentation: .legacyOverlay)
                .frame(height: Theme.Layout.FloatingChrome.miniPlayerHeight)
                .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
                .modifier(NowPlayingZoomSourceReporter())
            #endif
            GlassTabBar(items: IOSTab.barItems, selection: compactTabSelection, onReselect: popToRoot)
                .frame(height: Theme.Layout.FloatingChrome.tabBarHeight)
                .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
        }
        .padding(.bottom, Theme.Layout.FloatingChrome.bottomMargin)
        .frame(height: compactBottomChromeHeight)
        .background {
            // Transparent padding and gaps belong to the chrome too. A hit
            // shape alone stops taps reaching the page; a tap gesture here
            // would win iPadOS 16's fuzzy finger hit-testing over the buttons.
            Color.clear
                .contentShape(Rectangle())
                .accessibilityHidden(true)
        }
    }

    // MARK: - Navigation & Cover Flow coordination

    private var activeShortcut: LandscapeShortcut? {
        coverFlowShortcut(path: activePath) ?? .tab(selectedTab)
    }

    private func coverFlowShortcut(path: [Destination]) -> LandscapeShortcut? {
        guard let last = path.last else { return .tab(selectedTab) }
        guard selectedTab == .library, path.count == 1 else { return nil }
        let shortcut = LandscapeShortcut.library(last)
        return LandscapeShortcut.trailing.contains(shortcut) ? shortcut : nil
    }

    private func coverFlowPage(after shortcut: LandscapeShortcut) -> CoverFlowOverlay.Page? {
        guard windowSettings.wideCoverFlowEnabled else { return nil }
        switch shortcut {
        case .tab(let tab):
            let poppedToRoot = tab == .library || tab == selectedTab
            return CoverFlowOverlay.Page(tab: tab, path: poppedToRoot ? [] : binding(for: tab).wrappedValue)
        case .library(let destination):
            return CoverFlowOverlay.Page(tab: .library, path: [destination])
        }
    }

    private var coverFlowTransition: AnyTransition {
        guard coverFlowAnimatesSlide, !reduceMotion, !AppAnimation.PageSwitch.fades else { return .opacity }
        return .asymmetric(
            insertion: .identity,
            removal: .modifier(active: CoverFlowPush(phase: 1, leaving: true),
                               identity: CoverFlowPush(phase: 0, leaving: true))
        )
    }

    private func selectLandscapeShortcut(_ shortcut: LandscapeShortcut) {
        if isCoverFlowUp, let select = CoverFlowControls.shared.select {
            return select(shortcut)
        }
        openShortcut(shortcut)
    }

    private func openShortcut(_ shortcut: LandscapeShortcut) {
        let order = LandscapeShortcut.leading + LandscapeShortcut.trailing
        let from = coverFlowShortcut(path: activePath).flatMap { order.firstIndex(of: $0) } ?? 0
        slide(forward: (order.firstIndex(of: shortcut) ?? 0) >= from) {
            applyShortcut(shortcut)
        }
    }

    private func applyShortcut(_ shortcut: LandscapeShortcut) {
        switch shortcut {
        case .tab(let tab):
            if tab == .library || selectedTab == tab { popToRoot(tab) }
            selectedTab = tab
            if tab == .search { searchFocusRequested = true }
        case .library(let destination):
            if destination == .cloud && !account.hasAuthCookie {
                showLogin = true
                return
            }
            selectedTab = .library
            libraryPath = [destination]
        }
    }

    private func goBack() {
        if isCoverFlowUp, let back = CoverFlowControls.shared.back {
            return back()
        }
        let path = binding(for: selectedTab)
        guard !path.wrappedValue.isEmpty else { return }
        slide(forward: false) { _ = path.wrappedValue.popLast() }
    }

    private func toggleCoverFlow() {
        coverFlowAnimatesSlide = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            settings.wideCoverFlowEnabled.toggle()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            coverFlowAnimatesSlide = true
        }
    }

    private func openSettings() {
        guard !isShowingSettings else { return }
        if isCoverFlowUp {
            // Leave Cover Flow smoothly when opening Settings from a Cover Flow page.
            slide(forward: true) {
                var path = binding(for: selectedTab).wrappedValue
                path.appendIfNotCurrent(.sidebar(.settings))
                binding(for: selectedTab).wrappedValue = path
            }
        } else {
            var path = binding(for: selectedTab).wrappedValue
            path.appendIfNotCurrent(.sidebar(.settings))
            binding(for: selectedTab).wrappedValue = path
        }
    }

    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home: homePath = []
        case .search: searchPath = []
        case .library: libraryPath = []
        }
    }

    /// Pops a NavigationStack destination without triggering the underlying UIKit pop
    /// animation, while preserving SwiftUI's transaction so CoverFlowOverlay's removal
    /// transition stays alive for its Core Animation slide-away.
    private func popWithoutAnimation(_ path: Binding<[Destination]>) {
        #if os(iOS)
        UIView.performWithoutAnimation {
            _ = path.wrappedValue.popLast()
        }
        #else
        _ = path.wrappedValue.popLast()
        #endif
    }

    private func slide(forward: Bool, _ change: @escaping () -> Void) {
        PageSlideDirection.forward = forward
        PageSlideDirection.leavingForward = forward
        let from = selectedTab
        let leavingCoverFlow = isCoverFlowUp
        leavingTab = from
        leavingTabCoveredByCoverFlow = leavingCoverFlow
        change()
        #if os(iOS)
        dismissLegacyIPadKeyboard()
        #endif
        guard selectedTab != from else {
            leavingTab = nil
            leavingTabCoveredByCoverFlow = false
            return settle()
        }
        // Mac 原地淡入淡出，减弱动态效果时也保留；iPhone / iPad 左右推入。
        // 动画由 `tabPage` 的 `.animation(_:value: pagerTab)` 提供。这里不用 `withAnimation`：
        // 它会另开一次事务，三个标签页的视图树就要在点下的那一帧里更新两遍。
        pagerTab = selectedTab
        settle()

        func settle() {
            slideCount += 1
            let count = slideCount
            DispatchQueue.main.asyncAfter(deadline: .now() + AppAnimation.PageSwitch.duration + 0.3) {
                guard count == slideCount else { return }
                leavingTab = nil
                leavingTabCoveredByCoverFlow = false
                PageSlideDirection.forward = true
            }
        }
    }

    private func navigate(to destination: Destination) {
        if case .sidebar(let item) = destination {
            switch item {
            case .home:
                openShortcut(.tab(.home))
            case .search:
                openShortcut(.tab(.search))
            case .account:
                openShortcut(.tab(.library))
            case .collections:
                openShortcut(.library(.collections))
            case .recents:
                openShortcut(.library(.recents))
            case .cloud:
                openShortcut(.library(.cloud))
            case .downloaded:
                openShortcut(.library(.downloaded))
            case .playlist(let id):
                pushOnActiveTab(.playlist(id))
            case .daily:
                pushOnActiveTab(.daily)
            case .likedSongs, .settings, .fm:
                pushOnActiveTab(destination)
            }
        } else {
            pushOnActiveTab(destination)
        }
    }

    private func pushOnActiveTab(_ destination: Destination) {
        let path = binding(for: selectedTab)
        var destinations = path.wrappedValue
        destinations.appendIfNotCurrent(destination)
        path.wrappedValue = destinations
    }

    #if os(iOS)
    private func dismissLegacyIPadKeyboard() {
        guard iPadChrome == .legacy else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }
    #endif

    private func openDestination(_ destination: Destination) {
        #if os(macOS)
        guard player.showNowPlaying else {
            navigate(to: destination)
            return
        }

        destinationAfterPlayerDismissal = destination
        player.showNowPlaying = false
        #else
        player.showNowPlaying = false
        navigate(to: destination)
        #endif
    }

    #if os(macOS)
    private var needsCurrentArtwork: Bool {
        settings.showMainWindowAmbientBackground || player.hasCurrentTrack
    }
    #endif
}

#if os(macOS)
// MARK: - Cursor override

/// Claims the arrow cursor over the whole now-playing page. AppKit cursor
/// rects ignore hit-testing, so without this the split-view divider's resize
/// cursor leaks through the full-window overlay wherever the divider sits (#6).
struct ArrowCursorOverride: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorOverrideView { CursorOverrideView() }

    func updateNSView(_ nsView: CursorOverrideView, context: Context) {}

    final class CursorOverrideView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .arrow)
        }
    }
}

// MARK: - Main window configurator

/// Grabs the single main `NSWindow` once it exists and installs a close
/// interceptor: Cmd+W / the red button *hide* the window (`orderOut`) instead
/// of destroying the single-instance `Window` scene. Destroying the scene left
/// the app running with no way to reopen it (#60/#66/#70); hiding keeps the
/// SwiftUI scene fully alive so `AppDelegate.applicationShouldHandleReopen`
/// can front it again on a Dock click. Every other window-delegate callback is
/// forwarded untouched to SwiftUI's own delegate.
struct MainWindowConfigurator: NSViewRepresentable {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    let showsNowPlaying: Bool
    var onFullScreenChange: (Bool) -> Void = { _ in }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WindowHost {
        let view = WindowHost(frame: .zero)
        let coordinator = context.coordinator
        coordinator.onFullScreenChange = onFullScreenChange
        view.windowDidChange = { [weak coordinator, weak view] in
            guard let view else { return }
            coordinator?.scheduleConfiguration(from: view)
        }
        return view
    }

    func updateNSView(_ view: WindowHost, context: Context) {
        let coordinator = context.coordinator
        coordinator.onFullScreenChange = onFullScreenChange
        let showsNavigationBar = compactWindowLayout && !showsNowPlaying
        guard coordinator.showsNavigationBar != showsNavigationBar || coordinator.window !== view.window else { return }
        coordinator.showsNavigationBar = showsNavigationBar
        coordinator.scheduleConfiguration(from: view)
    }

    static func dismantleNSView(_ view: WindowHost, coordinator: Coordinator) {
        view.windowDidChange = nil
        coordinator.detach()
    }

    final class WindowHost: NSView {
        var windowDidChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowDidChange?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        private(set) weak var window: NSWindow?
        private weak var forwardee: NSWindowDelegate?
        private weak var configurationHost: NSView?
        private var hasScheduledConfiguration = false
        private var isApplyingChrome = false
        private var windowObservers: [NSObjectProtocol] = []
        private var fullScreenUpdate: Task<Void, Never>?
        private var titlebarMouseMonitor: Any?
        var showsNavigationBar = false
        var onFullScreenChange: (Bool) -> Void = { _ in }

        /// Keep the standard window controls while removing all toolbar chrome.
        private func applyWindowToolbarVisibility() {
            guard !isApplyingChrome, let window else { return }
            isApplyingChrome = true
            defer { isApplyingChrome = false }
            let visibility: NSWindow.TitleVisibility = showsNavigationBar ? .visible : .hidden
            if window.titleVisibility != visibility { window.titleVisibility = visibility }
            if window.titlebarAppearsTransparent == showsNavigationBar {
                window.titlebarAppearsTransparent = !showsNavigationBar
            }
            if showsNavigationBar, window.toolbarStyle != .unifiedCompact {
                window.toolbarStyle = .unifiedCompact
            }
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            // Only the titlebar strip drags the window; content clicks never move it.
            if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
            if let toolbar = window.toolbar, toolbar.isVisible != showsNavigationBar {
                toolbar.isVisible = showsNavigationBar
            }
            let fullScreen = window.styleMask.contains(.fullScreen)
            onFullScreenChange(fullScreen)
            // Keep AppKit's controls even when the wide layout has no toolbar.
            // Full screen owns their visibility while its titlebar is revealed.
            if !fullScreen {
                for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                    if let button = window.standardWindowButton(buttonType), button.isHidden {
                        button.isHidden = false
                    }
                }
            }
        }

        func attach(to window: NSWindow?) {
            guard window !== self.window else { return }
            detach()
            guard let window else { return }
            self.window = window
            window.isReleasedWhenClosed = false
            installTitlebarDoubleClickHandler()
            // Insert ourselves as the delegate, forwarding to whatever
            // delegate SwiftUI installed.
            if window.delegate !== self {
                forwardee = window.delegate
                window.delegate = self
            }
            AppDelegate.shared?.mainWindow = window
            observeFullScreenChanges(of: window)
            observeWindowVisibility(of: window)
            refreshWindowVisibility()
        }

        func detach() {
            configurationHost = nil
            fullScreenUpdate?.cancel()
            fullScreenUpdate = nil
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
            windowObservers.removeAll()
            if let titlebarMouseMonitor { NSEvent.removeMonitor(titlebarMouseMonitor) }
            titlebarMouseMonitor = nil
            if let window {
                if window.delegate === self { window.delegate = forwardee }
                if AppDelegate.shared?.mainWindow === window { AppDelegate.shared?.mainWindow = nil }
            }
            window = nil
            forwardee = nil
        }

        /// Keep title-bar double clicks consistent regardless of the system's
        /// minimize/zoom preference, without intercepting content or window buttons.
        private func installTitlebarDoubleClickHandler() {
            titlebarMouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseUp]
            ) { [weak self] event in
                guard let window = self?.window, event.window === window,
                      event.clickCount == 2, !window.styleMask.contains(.fullScreen),
                      let frameView = window.contentView?.superview else { return event }
                let titlebarHeight = window.frame.height - window.contentLayoutRect.height
                let point = frameView.convert(event.locationInWindow, from: nil)
                let titlebar = NSRect(
                    x: frameView.bounds.minX,
                    y: frameView.isFlipped ? frameView.bounds.minY : frameView.bounds.maxY - titlebarHeight,
                    width: frameView.bounds.width, height: titlebarHeight
                )
                guard titlebar.contains(point) else { return event }
                var hit = frameView.hitTest(point)
                while let view = hit {
                    if view is NSControl { return event }
                    hit = view.superview
                }
                if event.type == .leftMouseUp { window.performZoom(nil) }
                return nil
            }
        }

        func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
            window.screen?.visibleFrame ?? newFrame
        }

        /// Reapply the floating layout when AppKit hands chrome back after
        /// a full-screen transition.
        private func observeFullScreenChanges(of window: NSWindow) {
            let center = NotificationCenter.default
            for name in [
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification
            ] {
                windowObservers.append(center.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window, self.window === window else { return }
                        self.reassertChromeState()
                        self.fullScreenUpdate?.cancel()
                        // Reapply once SwiftUI finishes committing window chrome.
                        self.fullScreenUpdate = Task { @MainActor [weak self] in
                            do { try await Task.sleep(for: .milliseconds(100)) }
                            catch { return }
                            self?.reassertChromeState()
                        }
                    }
                })
            }
        }

        /// SwiftUI keeps the page's `TimelineView`s ticking while the window
        /// is off screen, so track the states that take it there — and bring
        /// it back — and tell `MainWindowVisibility`.
        private func observeWindowVisibility(of window: NSWindow) {
            let center = NotificationCenter.default
            for name in [
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didChangeOcclusionStateNotification
            ] {
                windowObservers.append(center.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window, self.window === window else { return }
                        self.refreshWindowVisibility()
                    }
                })
            }
        }

        /// Pause animated leaves without removing their hosting trees.
        private func refreshWindowVisibility() {
            guard let window else { return }
            let onScreen = window.isVisible && !window.isMiniaturized
            MainWindowVisibility.shared.update(
                isVisible: onScreen && window.occlusionState.contains(.visible),
                isOnScreen: onScreen
            )
        }

        private func reassertChromeState() {
            applyWindowToolbarVisibility()
            refreshWindowVisibility()
        }

        func scheduleConfiguration(from host: NSView) {
            configurationHost = host
            guard !hasScheduledConfiguration else { return }
            hasScheduledConfiguration = true

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.hasScheduledConfiguration = false
                guard let host = self.configurationHost else { return }
                self.attach(to: host.window)
                self.applyWindowToolbarVisibility()
            }
        }

        func windowDidUpdate(_ notification: Notification) {
            forwardee?.windowDidUpdate?(notification)
            // Mission Control also updates windows. Chrome belongs to explicit
            // configuration/full-screen changes, not every compositor update.
        }

        func windowDidResize(_ notification: Notification) {
            forwardee?.windowDidResize?(notification)
            refreshWindowVisibility()
        }

        // Hide instead of close; keep the scene alive.
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            sender.orderOut(nil)
            refreshWindowVisibility()
            return false
        }

        // Transparently forward every other delegate callback to SwiftUI.
        override func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || (forwardee?.responds(to: aSelector) ?? false)
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if forwardee?.responds(to: aSelector) == true { return forwardee }
            return super.forwardingTarget(for: aSelector)
        }
    }
}

#endif

// MARK: - Toast

struct ToastView: View {
    let toast: Toast

    var body: some View {
        Text(toast.message)
            .font(.system(size: 12.5, weight: .medium))
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .compatGlass(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
    }
}

/// Shows the current toast at the top of a surface. The now-playing page is
/// presented above the window root (a full-screen cover on iOS, an AppKit
/// surface on macOS), so it hosts its own copy while the root hides theirs.
struct ToastOverlay: ViewModifier {
    @ObservedObject private var center = ToastCenter.shared
    var enabled = true
    var topPadding: CGFloat = 8

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            ZStack {
                if enabled, let toast = center.current {
                    ToastView(toast: toast)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .padding(.top, topPadding)
                        .frame(maxWidth: 460)
                        .padding(.horizontal, 16)
                }
            }
            .allowsHitTesting(false)
            .animation(.spring(duration: 0.3), value: center.current)
        }
    }
}

/// The same page content can be the initial root or a native navigation destination.
struct SidebarDestinationView: View {
    let item: SidebarItem
    var searchFocusRequested: Binding<Bool> = .constant(false)
    var onPlaylistDeleted: (() -> Void)? = nil
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openLogin) private var openLogin

    @ViewBuilder
    var body: some View {
        switch item {
        case .downloaded:
            DownloadedMusicView()
        case .home:
            HomeView()
        case .fm:
            FMView()
        case .account:
            AccountDetailsView()
        case .settings:
            SettingsView()
                .navigationTitle("设置")
        case .search:
            // 探索 (search plus the 精选 shelves) lives in the detail column on both Mac and iPad.
            SearchView(query: "", focusRequested: searchFocusRequested).id(account.sessionRevision)
        case .likedSongs:
            if account.likedSongsPlaylist != nil || !AggregateMode.shared.providers.isEmpty {
                LikedSongsView()
            } else {
                loginPrompt
            }
        case .daily:
            DailySongsView()
        case .recents:
            RecentsView()
        case .collections:
            CollectionsView()
        case .cloud:
            CloudView()
        case .playlist(let id):
            PlaylistDetailView(playlistID: id, onDeleted: onPlaylistDeleted)
                .id(id)
        }
    }

    private var loginPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "heart.circle")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)
            Text("登录后查看你喜欢的音乐")
                .font(.headline)
            Button("登录") { openLogin() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
