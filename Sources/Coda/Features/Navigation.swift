import Combine
import SwiftUI

extension Notification.Name {
    static let showDownloadedMusic = Notification.Name("Coda.showDownloadedMusic")
    static let showSettings = Notification.Name("Coda.showSettings")
    static let toggleCoverFlow = Notification.Name("Coda.toggleCoverFlow")
}

private struct OpenLoginKey: EnvironmentKey {
    static let defaultValue = EnvironmentAction(router: ActionRouter())
}

private struct PopDestinationKey: EnvironmentKey {
    static let defaultValue: EnvironmentAction? = nil
}

/// Keeps an environment action equal across body passes; see `DestinationRouter`.
/// A bare closure would be a new environment value on every window update, and
/// SwiftUI then re-checks every node of all three tabs that reads the environment
/// (about 60 ms per update on a Mac).
final class ActionRouter {
    fileprivate var handler: () -> Void = {}

    func action(_ handler: @escaping () -> Void) -> EnvironmentAction {
        self.handler = handler
        return EnvironmentAction(router: self)
    }
}

struct EnvironmentAction: Equatable {
    fileprivate let router: ActionRouter

    func callAsFunction() { router.handler() }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.router === rhs.router }
}

private struct OpenDestinationKey: EnvironmentKey {
    static let defaultValue = OpenDestinationAction(router: DestinationRouter())
}

/// Forwards to the injecting view's latest navigation handler. The window
/// rebuilds that handler on every body pass; injected as a bare closure, each
/// new one counted as a changed environment value and re-evaluated every row
/// and card reading it (over a thousand track-row bodies on cold launch).
final class DestinationRouter {
    fileprivate var handler: (Destination) -> Void = { _ in }

    /// Points this router at `handler` and returns its action, which stays
    /// equal across body passes.
    func action(_ handler: @escaping (Destination) -> Void) -> OpenDestinationAction {
        self.handler = handler
        return OpenDestinationAction(router: self)
    }
}

struct OpenDestinationAction: Equatable {
    fileprivate let router: DestinationRouter

    func callAsFunction(_ destination: Destination) { router.handler(destination) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.router === rhs.router }
}

extension EnvironmentValues {
    var popDestination: EnvironmentAction? {
        get { self[PopDestinationKey.self] }
        set { self[PopDestinationKey.self] = newValue }
    }

    var openLogin: EnvironmentAction {
        get { self[OpenLoginKey.self] }
        set { self[OpenLoginKey.self] = newValue }
    }

    var openDestination: OpenDestinationAction {
        get { self[OpenDestinationKey.self] }
        set { self[OpenDestinationKey.self] = newValue }
    }
}

@MainActor
private final class PlayerPanelState: ObservableObject {
    static let shared = PlayerPanelState()
    @Published private(set) var activePanel: RightPanel?

    private init() {
        let player = PlayerService.shared
        activePanel = player.activePanel
        player.$activePanel.removeDuplicates().assign(to: &$activePanel)
    }
}

struct PlayerChromeModifier: ViewModifier {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    @ObservedObject private var panelState = PlayerPanelState.shared
    let geometry: MainColumnGeometry

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .trailing) {
                rightPanel
            }
            .animation(AppAnimation.standard, value: panelState.activePanel)
    }

    @ViewBuilder
    private var rightPanel: some View {
        if let panel = panelState.activePanel {
            Group {
                switch panel {
                case .lyrics:
                    LyricsPanel()
                case .queue:
                    QueuePanel()
                }
            }
            .padding(.top, DesktopChromeLayout.topInset + 6)
            .padding(.bottom, LandscapeChromeBar.clearance + 10)
            .padding(.trailing, 16)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }
}

#if !os(macOS)
private enum DesktopChromeLayout {
    static let topInset: CGFloat = 6
}
#endif

enum SidebarItem: Hashable {
    case downloaded
    case home
    case fm
    case search
    case account
    case settings
    case likedSongs
    case daily
    case recents
    case collections
    case cloud
    case playlist(Int)
}

enum Destination: Hashable {
    case sidebar(SidebarItem)
    case downloaded, downloadTasks
    case settings(SettingsPage)
    case playlist(Int)
    case radarPlaylist(Int)
    case album(Int)
    case artist(Int)
    case artistSection(Int, ArtistSection)
    case daily
    case toplists
    case providerToplists(MusicProvider)
    case newAlbums
    case recommendedArtists
    case recents
    case playRanking
    case listeningReport
    case collections
    case librarySection(LibrarySection)
    case cloud
    case search(String)
    case searchKind(SearchKindRoute)
    case qqBrowse(QQMusicBrowseKind)
    case exploreCategory(String)
    case aggregate(AggregatePage)
    case platformPlaylists(MusicProvider)
}

extension Destination {
    /// Only an explicit sidebar route replaces the selected root. Page links
    /// keep their own history, even when the sidebar has an equivalent entry.
    var sidebarRoot: SidebarItem? {
        guard case .sidebar(let item) = self else { return nil }
        return item
    }
}

extension Array where Element == Destination {
    mutating func appendIfNotCurrent(_ destination: Destination) {
        guard last != destination else { return }
        append(destination)
    }
}

/// Registers all shared navigation destinations on a stack.
struct DestinationsModifier: ViewModifier {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    @EnvironmentObject private var account: AccountStore
    #if os(iOS)
    @Environment(\.sceneScrollPage) private var scrollPage
    @Environment(\.mainColumnGeometry) private var mainColumnGeometry
    @Environment(\.iPadChrome) private var iPadChrome
    #endif

    func body(content: Content) -> some View {
        content.navigationDestination(for: Destination.self) { destination in
            ReplaceableDestination(destination: destination) { shown in
                sizedDestinationView(for: shown)
                    #if os(iOS)
                    .environment(\.sceneScrollPage, .init(section: scrollPage?.section ?? .home,
                                                        path: [shown]))
                    #endif
            }
            .id(destination)
            .environment(\.pushedDestination, destination)
            .playerContentInset()
            .appNavigationBarBackground()
        }
    }

    @ViewBuilder
    private func sizedDestinationView(for destination: Destination) -> some View {
        if compactWindowLayout {
            destinationView(for: destination)
                .navigationBarBackButtonHidden(false)
        } else {
        #if os(iOS)
        if let mainColumnGeometry, iPadChrome == .legacy {
            destinationView(for: destination)
                .navigationBarBackButtonHidden(true)
                .background(EdgeSwipePopEnabler())
                .legacyIPadContentClearance(geometry: mainColumnGeometry)
        } else if let mainColumnGeometry {
            // Pushed pages need their own subscription: NavigationStack can
            // retain the environment captured when the destination was pushed.
            IPadDetailColumnContent(geometry: mainColumnGeometry) {
                destinationView(for: destination)
                    .navigationBarBackButtonHidden(true)
                    .background(EdgeSwipePopEnabler())
                    .nativeIPadWideTopClearance()
            }
        } else {
            destinationView(for: destination)
        }
        #else
        destinationView(for: destination)
            .navigationBarBackButtonHidden(true)
            .desktopContentClearance()
        #endif
        }
    }

    @ViewBuilder
    private func destinationView(for destination: Destination) -> some View {
        switch destination {
        case .sidebar(let item):
            SidebarDestinationView(item: item)
        case .downloaded:
            DownloadedMusicView()
        case .downloadTasks:
            DownloadTasksView()
        case .settings(let page):
            SettingsPageView(page: page)
        case .playlist(let id):
            PlaylistDetailView(playlistID: id, isLikedList: id == account.likedSongsPlaylist?.id)
        case .radarPlaylist(let id):
            PlaylistDetailView(playlistID: id, recommendationContext: .radar)
        case .album(let id):
            AlbumDetailView(albumID: id)
        case .artist(let id):
            ArtistDetailView(artistID: id)
        case .artistSection(let id, let section):
            ArtistSectionView(artistID: id, section: section)
        case .daily:
            DailySongsView()
        case .toplists:
            ToplistsView()
        case .providerToplists(let provider):
            ProviderToplistsView(provider: provider)
        case .newAlbums:
            HomeBrowseView(kind: .albums)
        case .recommendedArtists:
            HomeBrowseView(kind: .artists)
        case .recents:
            RecentsView()
        case .playRanking:
            AccountDetailsView(rankingOnly: true)
        case .listeningReport:
            ListeningReportView()
        case .collections:
            CollectionsView()
        case .librarySection(let section):
            LibrarySectionView(section: section)
        case .cloud:
            CloudView()
        case .search(let query):
            SearchView(query: query)
        case .searchKind(let route):
            SearchKindView(route: route)
        case .qqBrowse(let kind):
            QQMusicBrowseView(kind: kind)
        case .exploreCategory(let category):
            ExploreCategoryView(category: category)
        case .aggregate(let page):
            AggregatePageView(page: page)
        case .platformPlaylists(let provider):
            PlatformPlaylistsView(provider: provider)
        }
    }
}

extension View {
    func desktopContentClearance() -> some View {
        #if os(macOS)
        modifier(DesktopContentClearance())
        #else
        self
        #endif
    }

    /// Legacy iPad's canvas owns the shared top edge beside the sidebar.
    func pageHeaderTopPadding(_ defaultPadding: CGFloat) -> some View {
        #if os(iOS)
        modifier(PageHeaderTopPadding(defaultPadding: defaultPadding))
        #else
        // Desktop's shared column owns the first content edge.
        self
        #endif
    }

    func legacyIPadContentClearance(geometry: MainColumnGeometry) -> some View {
        #if os(iOS)
        modifier(LegacyIPadContentClearance(geometry: geometry))
        #else
        self
        #endif
    }

    /// Reserves room below the floating top chrome on iPadOS 26+ wide windows
    /// while letting scrolling content pass smoothly behind the glass buttons.
    func nativeIPadWideTopClearance() -> some View {
        #if os(iOS)
        modifier(NativeIPadWideTopClearance())
        #else
        self
        #endif
    }

    @ViewBuilder
    fileprivate func iPadDestinationBackButton() -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            safeAreaInset(edge: .top, alignment: .leading, spacing: 12) {
                IPadDestinationBackButton()
                    .padding(.leading, 20)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }

    func playerChrome(geometry: MainColumnGeometry) -> some View {
        modifier(PlayerChromeModifier(geometry: geometry))
    }

    /// Reserve the dock inside each destination; a split-view-level inset can
    /// be lost on pushes on iPadOS 16. Keep the scroll viewport full-height so
    /// the translucent dock can blur the content passing behind it.
    @ViewBuilder
    func playerContentInset() -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            modifier(IPadPlayerContentInset())
        } else {
            self
        }
        #else
        // The macOS floating bar and legacy iPhone chrome use explicit trailing
        // PlayerClearanceSpacer content instead.
        self
        #endif
    }

    func appDestinations() -> some View {
        appNavigationBarBackground()
            .modifier(DestinationsModifier())
    }
}

#if os(iOS)
private struct PageHeaderTopPadding: ViewModifier {
    var phoneLayout = PhonePageLayout()
    let defaultPadding: CGFloat
    @Environment(\.iPadChrome) private var chrome

    func body(content: Content) -> some View {
        content.padding(.top, UIDevice.current.userInterfaceIdiom == .pad && !phoneLayout.isEnabled && chrome == .legacy
                        ? 0 : defaultPadding)
    }
}

private struct IPadPlayerContentInset: ViewModifier {
    @Environment(\.compactWindowLayout) private var compactWindowLayout

    @ViewBuilder
    func body(content: Content) -> some View {
        if compactWindowLayout {
            content
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: LandscapeChromeBar.clearance)
            }
        }
    }
}

/// Top clearance for iPadOS 26+ wide windows so scrolled content starts below
/// the floating top glass controls and passes smoothly behind them while scrolling.
private struct NativeIPadWideTopClearance: ViewModifier {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    @Environment(\.iPadChrome) private var chrome

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad, chrome == .native, !compactWindowLayout {
            content.safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: 56)
            }
        } else {
            content
        }
    }
}

/// Apply to every navigation destination, rather than to NavigationStack:
/// iPadOS 16 does not reliably forward stack-level safe areas after pushes.
private struct LegacyIPadContentClearance: ViewModifier {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    @ObservedObject var geometry: MainColumnGeometry
    @Environment(\.iPadChrome) private var chrome
    @Environment(\.legacyIPadSystemInsets) private var systemInsets
    @Environment(\.legacyIPadKeyboardOverlap) private var keyboardOverlap

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad, chrome == .legacy, !compactWindowLayout {
            content
                .environment(\.musicLibraryContentWidth, geometry.layout.width)
                // Safe-area insets, not padding: padding ends the scroll
                // viewport at the bars, so rows are cut off in a straight line
                // there instead of passing behind the floating glass.
                .safeAreaInset(edge: .top, spacing: 0) {
                    Color.clear.frame(height: systemInsets.top + 56)
                        .allowsHitTesting(false)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Color.clear.frame(height: systemInsets.bottom + keyboardOverlap)
                        .allowsHitTesting(false)
                }
                .background(LegacyIPadHostingSafeAreaProbe())
        } else {
            content
        }
    }
}

/// A compact floating control shares the sidebar and player surface on pushed pages.
private struct IPadDestinationBackButton: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.popDestination) private var popDestination

    var body: some View {
        Button {
            if let popDestination { popDestination() }
            else { dismiss() }
        } label: {
            Image(systemName: "chevron.backward")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .foregroundStyle(Theme.accent)
        .modifier(IPadFloatingSurface())
        .accessibilityLabel("返回")
        .accessibilityIdentifier("iPad.destination.back")
    }
}

/// `navigationBarBackButtonHidden(true)` also stops UIKit's edge-swipe pop:
/// the navigation controller's own gesture delegate refuses to begin while
/// the back button is hidden. Wide iPad pages hide it for the floating back
/// button, so this probe hands the gesture a delegate that only asks whether
/// there is a page to go back to.
private struct EdgeSwipePopEnabler: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.install() }

    final class Probe: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            install()
        }

        func install() {
            guard window != nil else { return }
            // The pushed page's hosting controller is attached once it is on screen.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil,
                      let navigation = self.enclosing(UINavigationController.self),
                      let gesture = navigation.interactivePopGestureRecognizer else { return }
                gesture.isEnabled = true
                if gesture.delegate !== EdgeSwipePopDelegate.shared {
                    gesture.delegate = EdgeSwipePopDelegate.shared
                }
            }
        }
    }
}

@MainActor
private final class EdgeSwipePopDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = EdgeSwipePopDelegate()

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let navigation = gesture.view?.enclosing(UINavigationController.self) else { return false }
        // Starting a pop during a push or pop leaves the stack stuck mid-transition.
        return navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
    }

    /// Shelves and pages scrolling under the left edge wait for the edge swipe
    /// to fail, as they do under UIKit's own delegate.
    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other.view is UIScrollView
    }
}

/// Wide iPad Cover Flow draws over the page and hides the navigation stack
/// beneath it, so that stack's own edge swipe never sees the touch. While
/// `isEnabled`, a swipe in from the left edge of the canvas performs `action`.
struct CoverFlowEdgeSwipeBack: UIViewRepresentable {
    let isEnabled: Bool
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.coordinator = context.coordinator
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        context.coordinator.action = action
        context.coordinator.recognizer.isEnabled = isEnabled
    }

    static func dismantleUIView(_ probe: Probe, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Probe: UIView {
        weak var coordinator: Coordinator?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let coordinator else { return }
            // Cover Flow's touches land on the hosting view that draws it, not on
            // this probe, so the recognizer goes on that view's controller.
            if window != nil, let host = enclosing(UIViewController.self)?.view {
                coordinator.attach(to: host)
            } else {
                coordinator.detach()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var action: () -> Void = {}
        let recognizer = UIScreenEdgePanGestureRecognizer()

        override init() {
            super.init()
            recognizer.edges = .left
            recognizer.delegate = self
            recognizer.addTarget(self, action: #selector(handle(_:)))
        }

        func attach(to view: UIView) {
            guard recognizer.view !== view else { return }
            recognizer.view?.removeGestureRecognizer(recognizer)
            view.addGestureRecognizer(recognizer)
        }

        func detach() {
            recognizer.view?.removeGestureRecognizer(recognizer)
        }

        @objc private func handle(_ pan: UIScreenEdgePanGestureRecognizer) {
            guard pan.state == .ended, let view = pan.view else { return }
            if pan.translation(in: view).x > 60 || pan.velocity(in: view).x > 400 { action() }
        }

        /// Cover Flow's own drag and taps wait for the edge swipe to fail,
        /// which happens at once for touches that start away from the edge.
        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

private extension UIResponder {
    func enclosing<T: UIResponder>(_ type: T.Type) -> T? {
        var responder: UIResponder? = self
        while let current = responder {
            if let match = current as? T { return match }
            responder = current.next
        }
        return nil
    }
}

#endif

/// The two playback facts page chrome depends on. Observing PlayerService
/// itself would rebuild every page's spacer and toolbar on each progress tick.
@MainActor
final class PlayerChromeState: ObservableObject {
    static let shared = PlayerChromeState()
    @Published private(set) var hasCurrentTrack: Bool
    /// Settable so presentations bind to `$playerChrome.showNowPlaying`: a real
    /// `ObservedObject` projection keeps the transaction of a system dismissal
    /// (zoom swipe, cover close), which a hand-written `Binding(get:set:)` drops,
    /// and the zoom then loses its mini-player source. Writes go on to the player.
    @Published var showNowPlaying: Bool {
        didSet {
            guard !isMirroring, showNowPlaying != oldValue,
                  PlayerService.shared.showNowPlaying != showNowPlaying else { return }
            PlayerService.shared.showNowPlaying = showNowPlaying
        }
    }
    /// Set while the player's own value is copied in, so it isn't written back.
    private var isMirroring = false
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let player = PlayerService.shared
        hasCurrentTrack = player.hasCurrentTrack
        showNowPlaying = player.showNowPlaying
        player.$currentTrack.map { $0 != nil }.removeDuplicates()
            .assign(to: &$hasCurrentTrack)
        player.$showNowPlaying.removeDuplicates()
            .sink { [weak self] value in
                guard let self, self.showNowPlaying != value else { return }
                self.isMirroring = true
                self.showNowPlaying = value
                self.isMirroring = false
            }
            .store(in: &cancellables)
    }
}

/// Trailing spacer for scrollable pages so the last row clears the
/// floating player bar.
struct PlayerClearanceSpacer: View {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    @ObservedObject private var player = PlayerChromeState.shared

    var body: some View {
        if compactWindowLayout {
            Color.clear.frame(height: Theme.Layout.scrollBreathingMargin)
        } else {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            Color.clear.frame(height: Theme.Layout.scrollBreathingMargin)
        } else if #available(iOS 26.0, *) {
            // On iOS 26+, the native TabView bottom accessory automatically
            // expands the content safe area insets; keep only the breathing margin.
            Color.clear.frame(height: Theme.Layout.scrollBreathingMargin)
        } else {
            // On iOS < 26, customTabInterface floats above content and requires
            // explicit bottom clearance.
            Color.clear.frame(
                height: player.hasCurrentTrack
                    ? Theme.Layout.FloatingChrome.fullChromeClearance
                    : Theme.Layout.FloatingChrome.tabBarClearance
            )
        }
        #else
        Color.clear.frame(
            height: LandscapeChromeBar.clearance + Theme.Layout.scrollBreathingMargin
        )
        #endif
        }
    }
}

#if os(macOS)
enum DesktopChromeLayout {
    // Wide content extends under the transparent titlebar. Reserve room for
    // the traffic-light band and the floating glass top buttons (6 + 36 + 6).
    static let topInset: CGFloat = 48
}

private struct DesktopContentClearance: ViewModifier {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    @Environment(\.mainColumnGeometry) private var geometry

    func body(content: Content) -> some View {
        if compactWindowLayout {
            content
        } else if let geometry {
            DesktopColumnContent(geometry: geometry) { content }
        } else {
            content
        }
    }
}

private struct DesktopColumnContent<Content: View>: View {
    @ObservedObject var geometry: MainColumnGeometry
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .environment(\.musicLibraryContentWidth, geometry.layout.width)
            .contentMargins(.top, 0, for: .scrollContent)
            .safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: DesktopChromeLayout.topInset)
            }
    }
}

struct DesktopFloatingSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(FloatingGlassSurface(
            shape: RoundedRectangle(cornerRadius: 26, style: .continuous)))
    }
}

private struct DesktopDestinationBackButton: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.backward")
                .font(.body.weight(.semibold))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .foregroundStyle(Theme.accent)
        .modifier(DesktopFloatingSurface())
        .accessibilityLabel("返回")
    }
}
#endif
