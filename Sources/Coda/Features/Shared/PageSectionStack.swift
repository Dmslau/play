import SwiftUI

/// The sections of a long page, top to bottom. Mark each row `pageSection`.
///
/// iOS keeps SwiftUI's lazy stack. On a Mac that stack placed and measured its
/// rows again on every scrolled frame, and rebuilt each section that came back
/// into view. Here the rows are plain native views: the page only moves them.
struct PageSectionStack<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: spacing, content: content)
        #else
        LazyVStack(alignment: .leading, spacing: spacing, content: content)
        #endif
    }
}

extension View {
    /// One section of a `PageSectionStack`. On a Mac it is built shortly before
    /// it scrolls into view; until then it takes the height of the last built
    /// section of the same `kind`.
    @ViewBuilder
    func pageSection(kind: String, estimatedHeight: CGFloat) -> some View {
        #if os(macOS)
        PageSectionHost(content: self, kind: kind, estimatedHeight: estimatedHeight)
        #else
        self
        #endif
    }

    /// Keeps a shelf out of the surrounding page's per-frame scroll updates.
    @ViewBuilder
    func scrollIsolated() -> some View {
        #if os(macOS)
        modifier(ScrollIsolation())
        #else
        self
        #endif
    }
}

#if os(macOS)
import AppKit

private struct IsScrollIsolatedKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var isScrollIsolated: Bool {
        get { self[IsScrollIsolatedKey.self] }
        set { self[IsScrollIsolatedKey.self] = newValue }
    }
}

/// A shelf inside a `pageSection` is already apart from the page.
private struct ScrollIsolation: ViewModifier {
    @Environment(\.isScrollIsolated) private var isScrollIsolated

    @ViewBuilder
    func body(content: Content) -> some View {
        if isScrollIsolated { content } else { PageSectionHost(content: content) }
    }
}

/// Gives a part of a vertically scrolling page its own SwiftUI graph.
///
/// Every view inside a SwiftUI scroll view depends on the scroll offset. On a
/// Mac each wheel event then re-checked every card, row, button and hover area
/// the page had built. Behind a hosting view the page moves one NSView, and
/// the section does no work until it changes or is scrolled sideways itself.
private struct PageSectionHost<Content: View>: NSViewRepresentable {
    let content: Content
    /// Nil builds the content at once.
    var kind: String?
    var estimatedHeight: CGFloat = 0

    func makeNSView(context: Context) -> PageSectionView {
        let view = PageSectionView(kind: kind, estimatedHeight: estimatedHeight)
        view.update(hosted(context))
        return view
    }

    func updateNSView(_ view: PageSectionView, context: Context) {
        view.update(hosted(context))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: PageSectionView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: view.height(fitting: width))
    }

    /// A hosting boundary needs the full environment, including account,
    /// player, navigation actions and the current appearance.
    private func hosted(_ context: Context) -> AnyView {
        // The section keeps its own height whatever the measuring proposal is.
        AnyView(content.fixedSize(horizontal: false, vertical: true)
            .environment(\.isScrollIsolated, true)
            .environment(\.self, context.environment))
    }
}

private final class PageSectionView: NSHostingView<AnyView> {
    /// Sections of one kind have the same height, so a page keeps its length
    /// while the sections further down are still unbuilt.
    private static var knownHeights: [String: CGFloat] = [:]

    private let kind: String?
    private var unbuiltHeight: CGFloat
    private var measured: CGSize?
    private var content: AnyView?
    private(set) var isBuilt = false
    private weak var loader: PageSectionLoader?

    init(kind: String?, estimatedHeight: CGFloat) {
        self.kind = kind
        unbuiltHeight = kind.flatMap { Self.knownHeights[$0] } ?? estimatedHeight
        isBuilt = kind == nil
        super.init(rootView: AnyView(EmptyView()))
        safeAreaRegions = []
        sizingOptions = [.intrinsicContentSize]
    }

    @available(*, unavailable)
    required init(rootView: AnyView) { fatalError("init(rootView:) has not been implemented") }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ view: AnyView) {
        content = view
        guard isBuilt else { return }
        measured = nil
        rootView = view
    }

    func build() {
        guard !isBuilt, let content else { return }
        isBuilt = true
        isHidden = false
        laidOutSize = nil
        measured = nil
        rootView = content
        invalidateIntrinsicContentSize()
    }

    /// Frees a section far from the viewport; it keeps its place on the page.
    func unload() {
        guard isBuilt, kind != nil else { return }
        if let measured { unbuiltHeight = measured.height }
        isBuilt = false
        measured = nil
        rootView = AnyView(EmptyView())
    }

    // MARK: Height

    func height(fitting width: CGFloat) -> CGFloat {
        guard isBuilt else { return unbuiltHeight }
        if let measured, measured.width == width { return measured.height }
        if frame.width != width { setFrameSize(CGSize(width: width, height: max(frame.height, 1))) }
        let height = ceil(super.intrinsicContentSize.height)
        measured = CGSize(width: width, height: height)
        if let kind { Self.knownHeights[kind] = height }
        return height
    }

    override func invalidateIntrinsicContentSize() {
        measured = nil
        super.invalidateIntrinsicContentSize()
    }

    // MARK: Building

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        loader?.remove(self)
        loader = nil
        guard window != nil, let scrollView = enclosingScrollView else { return }
        loader = .attached(to: scrollView)
        loader?.add(self)
    }

    override func layout() {
        // Placed inside the viewport without a scroll: the page just appeared.
        if !isBuilt { loader?.buildIfVisible(self) }
        // AppKit asks every hosting view that moved in the window to lay out
        // again. Off screen that can wait until the page rests.
        if isBuilt, let loader, loader.isMoving, laidOutSize == bounds.size, !loader.isVisible(self) {
            isStale = true
            return
        }
        laidOutSize = bounds.size
        super.layout()
    }

    // MARK: Page movement

    /// The position in the window changes on every scrolled frame, and SwiftUI
    /// then updates all content below it. Nothing in a section needs it while
    /// the page moves, so it keeps the last one until the page rests or is clicked.
    private var windowOrigins: [NSPoint: NSPoint] = [:]
    private var laidOutSize: CGSize?
    private var isStale = false

    private var keepsPosition: Bool { isBuilt && loader?.isMoving == true && laidOutSize == bounds.size }

    override func convert(_ point: NSPoint, to view: NSView?) -> NSPoint {
        guard view == nil else { return super.convert(point, to: view) }
        if keepsPosition, let origin = windowOrigins[point] {
            isStale = true
            return origin
        }
        let origin = super.convert(point, to: nil)
        if windowOrigins.count > 16 { windowOrigins.removeAll() }
        windowOrigins[point] = origin
        return origin
    }

    override func convert(_ rect: NSRect, to view: NSView?) -> NSRect {
        guard view == nil, keepsPosition else { return super.convert(rect, to: view) }
        return NSRect(origin: convert(rect.origin, to: nil), size: rect.size)
    }

    /// AppKit visits every native view in the window on each scrolled frame, for
    /// layout and for its tracking areas. It passes over the hidden ones.
    /// A section that was just built stays until it has laid out once.
    func setOffscreen(_ offscreen: Bool) {
        guard offscreen != isHidden, !offscreen || !isBuilt || laidOutSize == bounds.size else { return }
        isHidden = offscreen
        if !offscreen, isStale { needsLayout = true }
    }

    func pageDidRest() {
        guard isStale else { return }
        isStale = false
        needsLayout = true
    }

    /// While the page moves beneath a resting pointer, SwiftUI hit tests the
    /// whole window for hover on every frame. Hover is ignored during a scroll
    /// anyway (`scrollAwareHover`), so that search can stop at the section.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let loader, loader.isMoving else { return super.hitTest(point) }
        if isHoverLookup { return frame.contains(point) ? self : nil }
        // Clicks and the start of a swipe must still find their real target.
        loader.rest()
        layoutSubtreeIfNeeded()
        return super.hitTest(point)
    }

    /// Only a vertical scroll may skip the search, as the page takes it wherever
    /// it lands. The page can still be gliding when a swipe sideways starts, and
    /// the shelf has to get every event of that swipe.
    private var isHoverLookup: Bool {
        guard let loader, let event = NSApp.currentEvent else { return true }
        switch event.type {
        case .scrollWheel:
            let isSideways = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                loader.isSidewaysSwipe = isSideways
                return false
            }
            if isSideways { loader.isSidewaysSwipe = true }
            // A mouse wheel has no phases; each step stands for itself.
            let isWheelStep = event.phase.isEmpty && event.momentumPhase.isEmpty
            return isWheelStep ? !isSideways : !loader.isSidewaysSwipe
        case .mouseMoved, .mouseEntered, .mouseExited: return true
        default: return false
        }
    }
}

/// Builds the sections of one page: at once when they enter the viewport, and
/// the next ones one at a time while the page rests, so most of a scroll only
/// meets sections that are already there.
@MainActor
private final class PageSectionLoader: NSObject {
    private static var key: UInt8 = 0
    /// In viewport heights beyond each edge of the viewport.
    private static let showDistance: CGFloat = 0.1
    private static let buildDistance: CGFloat = 3
    private static let keepDistance: CGFloat = 5

    private weak var scrollView: NSScrollView?
    private let sections = NSHashTable<PageSectionView>.weakObjects()
    private var lastMove: TimeInterval = -.infinity
    private(set) var isMoving = false
    var isSidewaysSwipe = false
    private var isScheduled = false

    static func attached(to scrollView: NSScrollView) -> PageSectionLoader {
        if let loader = objc_getAssociatedObject(scrollView, &key) as? PageSectionLoader { return loader }
        let loader = PageSectionLoader(scrollView: scrollView)
        objc_setAssociatedObject(scrollView, &key, loader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return loader
    }

    private init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        super.init()
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(pageMoved),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
    }

    func add(_ section: PageSectionView) {
        sections.add(section)
        schedule()
    }

    func remove(_ section: PageSectionView) { sections.remove(section) }

    func buildIfVisible(_ section: PageSectionView) {
        if let distance = distance(to: section), distance <= 0 { section.build() }
        schedule()
    }

    @objc private func pageMoved() {
        lastMove = ProcessInfo.processInfo.systemUptime
        isMoving = true
        for section in sections.allObjects {
            guard let distance = distance(to: section) else { continue }
            if distance <= 0, !section.isBuilt { section.build() }
            section.setOffscreen(distance > Self.showDistance)
        }
        schedule()
    }

    private func schedule() {
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            isScheduled = false
            prepareNext()
        }
    }

    func isVisible(_ section: PageSectionView) -> Bool { distance(to: section).map { $0 <= 0 } ?? true }

    func rest() {
        guard isMoving else { return }
        isMoving = false
        sections.allObjects.forEach { $0.pageDidRest() }
    }

    private func prepareNext() {
        guard ProcessInfo.processInfo.systemUptime - lastMove > 0.15 else { return schedule() }
        rest()
        var next: (section: PageSectionView, distance: CGFloat)?
        for section in sections.allObjects {
            guard let distance = distance(to: section) else { continue }
            if section.isBuilt {
                if distance > Self.keepDistance { section.unload() }
            } else if distance <= Self.buildDistance, distance < next?.distance ?? .infinity {
                next = (section, distance)
            }
        }
        guard let next else { return }
        next.section.build()
        schedule()
    }

    /// From the viewport's nearer edge, in viewport heights; zero or less is visible.
    private func distance(to section: PageSectionView) -> CGFloat? {
        guard let clip = scrollView?.contentView, clip.bounds.height > 0,
              section.window != nil, section.frame.height > 0 else { return nil }
        let frame = section.convert(section.bounds, to: clip)
        return max(frame.minY - clip.bounds.maxY, clip.bounds.minY - frame.maxY) / clip.bounds.height
    }
}
#endif
