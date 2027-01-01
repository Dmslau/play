import SwiftUI

#if os(iOS)
enum IPadChrome {
    case native
    case legacy
}

private struct IPadChromeKey: EnvironmentKey {
    static let defaultValue: IPadChrome = .legacy
}

private struct LegacyIPadSystemInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

private struct LegacyIPadKeyboardOverlapKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct NowPlayingTransitionNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var legacyIPadKeyboardOverlap: CGFloat {
        get { self[LegacyIPadKeyboardOverlapKey.self] }
        set { self[LegacyIPadKeyboardOverlapKey.self] = newValue }
    }

    var legacyIPadSystemInsets: EdgeInsets {
        get { self[LegacyIPadSystemInsetsKey.self] }
        set { self[LegacyIPadSystemInsetsKey.self] = newValue }
    }

    var nowPlayingTransitionNamespace: Namespace.ID? {
        get { self[NowPlayingTransitionNamespaceKey.self] }
        set { self[NowPlayingTransitionNamespaceKey.self] = newValue }
    }

    var iPadChrome: IPadChrome {
        get { self[IPadChromeKey.self] }
        set { self[IPadChromeKey.self] = newValue }
    }
}

@available(iOS 26.0, *)
private struct NativeIPadRoot: View {
    @Binding var path: [Destination]

    var body: some View {
        MainWindow(path: $path)
            .environment(\.iPadChrome, .native)
    }
}

private struct LegacyIPadRoot: View {
    @Binding var path: [Destination]
    @Environment(\.scenePhase) private var scenePhase
    @State private var lastActiveSystemInsets: EdgeInsets?
    @State private var keyboardOcclusion: CGFloat = 0

    var body: some View {
        // Keep one full-window canvas. Keyboard avoidance is applied once,
        // explicitly, to destinations and chrome rather than to this root.
        GeometryReader { viewport in
            let isCompact = viewport.size.width < WindowLayout.compactWidth
            let insets = scenePhase == .active ? viewport.safeAreaInsets
                : (lastActiveSystemInsets ?? viewport.safeAreaInsets)
            MainWindow(path: $path)
                .environment(\.iPadChrome, .legacy)
                .environment(\.legacyIPadSystemInsets, insets)
                .environment(\.legacyIPadKeyboardOverlap,
                             max(0, keyboardOcclusion - insets.bottom))
                .ignoresSafeArea(.container, edges: isCompact ? [] : .vertical)
                .onAppear {
                    if scenePhase == .active { lastActiveSystemInsets = viewport.safeAreaInsets }
                }
                .onChange(of: viewport.safeAreaInsets) { next in
                    if scenePhase == .active { lastActiveSystemInsets = next }
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active { lastActiveSystemInsets = viewport.safeAreaInsets }
                }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(LegacyIPadKeyboardObserver(occlusion: $keyboardOcclusion))
    }
}

@MainActor
private protocol LegacyKeyboardSafeAreaHosting {
    func configureLegacySafeArea(ownsContainerInsets: Bool, preservesContainerInsets: Bool)
}

extension UIHostingController: LegacyKeyboardSafeAreaHosting {
    fileprivate func configureLegacySafeArea(ownsContainerInsets: Bool, preservesContainerInsets: Bool) {
        if #available(iOS 16.4, *) {
            let excluded: SafeAreaRegions = ownsContainerInsets ? .all : .keyboard
            // The wide canvas owns its insets. Compact navigation restores
            // container regions so UIKit can reserve the real bar and indicators.
            let next = preservesContainerInsets
                ? safeAreaRegions.union(.container).subtracting(.keyboard)
                : safeAreaRegions.subtracting(excluded)
            if safeAreaRegions != next { safeAreaRegions = next }
        }
    }
}

@MainActor
private func configureLegacyHostingSafeAreas(_ controller: UIViewController,
                                            insideNavigation: Bool = false,
                                            preservesContainerInsets: Bool? = nil) {
    let preservesContainerInsets = preservesContainerInsets
        ?? ((controller.viewIfLoaded?.window?.bounds.width ?? .infinity) < WindowLayout.compactWidth)
    let ownsContainerInsets = insideNavigation || controller is UINavigationController
    (controller as? LegacyKeyboardSafeAreaHosting)?
        .configureLegacySafeArea(ownsContainerInsets: ownsContainerInsets,
                                  preservesContainerInsets: preservesContainerInsets)
    for child in controller.children {
        configureLegacyHostingSafeAreas(child, insideNavigation: ownsContainerInsets,
                                        preservesContainerInsets: preservesContainerInsets)
    }
}

/// A pushed destination can get a new hosting controller without resizing the
/// window. Configure that controller before it accepts text input as well.
struct LegacyIPadHostingSafeAreaProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.scheduleConfiguration() }

    final class Probe: UIView {
        private var pending = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleConfiguration()
        }
        func scheduleConfiguration() {
            guard window != nil, !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                if let root = self.window?.rootViewController { configureLegacyHostingSafeAreas(root) }
            }
        }
    }
}

/// Observe the keyboard in this window's coordinates, independently of
/// SwiftUI's keyboard-safe-area propagation through NavigationStack on iOS 16.
private struct LegacyIPadKeyboardObserver: UIViewRepresentable {
    @Binding var occlusion: CGFloat

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = { height, duration in
            guard occlusion != height else { return }
            withAnimation(.easeOut(duration: duration)) { occlusion = height }
        }
    }

    static func dismantleUIView(_ view: Probe, coordinator: Void) {
        view.onChange = nil
    }

    final class Probe: UIView {
        var onChange: ((CGFloat, TimeInterval) -> Void)?
        private var keyboardFrame: CGRect?
        private var updatePending = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
            for name in [UIResponder.keyboardWillChangeFrameNotification,
                         UIResponder.keyboardWillHideNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                                       name: name, object: nil)
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func keyboardChanged(_ notification: Notification) {
            if let root = window?.rootViewController { configureLegacyHostingSafeAreas(root) }
            if notification.name == UIResponder.keyboardWillHideNotification {
                keyboardFrame = nil
            } else {
                keyboardFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            }
            publish(duration: notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey]
                    as? TimeInterval ?? 0.25)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !updatePending else { return }
            updatePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updatePending = false
                if let root = self.window?.rootViewController {
                    configureLegacyHostingSafeAreas(root)
                }
                self.publish(duration: 0)
            }
        }

        private func publish(duration: TimeInterval) {
            guard let window else { return }
            guard let keyboardFrame else { onChange?(0, duration); return }
            let frame = window.convert(keyboardFrame, from: window.screen.coordinateSpace)
            let covered = window.bounds.intersection(frame)
            // Floating/split keyboards must not collapse the whole page.
            let docked = !covered.isNull && covered.width >= window.bounds.width * 0.95
                && covered.maxY >= window.bounds.maxY - 1
            onChange?(docked ? covered.height : 0, duration)
        }
    }
}

struct IPadSplitStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationSplitViewStyle(.balanced)
    }
}

/// Before iOS 18 the player is presented by UIKit rather than `fullScreenCover`.
/// A full-screen cover takes the page underneath out of the window once it is
/// up, so dragging the player down showed a black window, and the page was put
/// back with a flash on dismissal. An over-full-screen presentation keeps the
/// page in place underneath for the whole time the player is shown.
///
/// UIKit only mounts the player here (no system animation). Opening, closing
/// and the handle drag all run through `CoverZoomMotion`, which grows the
/// player out of the mini player and shrinks it back, like the iOS 18 zoom.
private struct OverFullScreenCover<CoverContent: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    var onDismiss: () -> Void
    @ViewBuilder var content: () -> CoverContent

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let anchor = UIViewController()
        anchor.view.backgroundColor = .clear
        anchor.view.isUserInteractionEnabled = false
        anchor.view.isAccessibilityElement = false
        return anchor
    }

    func updateUIViewController(_ anchor: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.anchor = anchor
        coordinator.onDismiss = onDismiss
        coordinator.wantsPresented = { isPresented }
        let binding = $isPresented
        coordinator.requestDismiss = { binding.wrappedValue = false }
        coordinator.makeContent = { AnyView(content()) }
        if let hosting = coordinator.hosting { hosting.rootView = AnyView(content()) }
        coordinator.sync()
    }

    static func dismantleUIViewController(_ anchor: UIViewController, coordinator: Coordinator) {
        coordinator.wantsPresented = { false }
        coordinator.sync()
    }

    @MainActor
    final class Coordinator {
        weak var anchor: UIViewController?
        var hosting: UIHostingController<AnyView>?
        var onDismiss: () -> Void = {}
        var wantsPresented: () -> Bool = { false }
        var requestDismiss: () -> Void = {}
        var makeContent: () -> AnyView = { AnyView(EmptyView()) }
        private var motion: CoverZoomMotion?
        private var isTransitioning = false
        private var syncScheduled = false

        /// Brings UIKit in line with the binding. Runs after the current
        /// SwiftUI update and never starts a transition while one is running.
        func sync() {
            guard !syncScheduled else { return }
            syncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncScheduled = false
                guard !self.isTransitioning else { return }
                if self.wantsPresented() { self.present() } else { self.dismiss() }
            }
        }

        private func present() {
            guard hosting == nil, let anchor, let window = anchor.view.window,
                  var top = window.rootViewController else { return }
            while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
            let hosting = UIHostingController(rootView: makeContent())
            hosting.modalPresentationStyle = .overFullScreen
            hosting.modalPresentationCapturesStatusBarAppearance = true
            hosting.view.backgroundColor = .clear
            // Hidden until the motion takes over, so the first mounted frame
            // never shows the player at full size.
            hosting.view.alpha = 0
            self.hosting = hosting
            let motion = CoverZoomMotion(surface: hosting.view) { [weak self] in
                self?.requestDismiss()
            }
            self.motion = motion
            isTransitioning = true
            top.present(hosting, animated: false) { [weak self] in
                motion.open { [weak self] in
                    self?.isTransitioning = false
                    self?.sync()
                }
            }
        }

        private func dismiss() {
            guard let hosting else { return }
            guard let presenter = hosting.presentingViewController else {
                finishDismissal()
                return
            }
            isTransitioning = true
            let unmount = { [weak self] in
                presenter.dismiss(animated: false) { [weak self] in
                    self?.finishDismissal()
                }
            }
            if let motion { motion.close(completion: unmount) } else { unmount() }
        }

        private func finishDismissal() {
            motion?.invalidate()
            motion = nil
            hosting = nil
            isTransitioning = false
            onDismiss()
            sync()
        }
    }
}

/// Drives the pre-iOS 18 player surface: grows it out of the mini player,
/// follows a downward drag from the handle, and shrinks it back into the mini
/// player with the release velocity. The surface keeps its full-size layout
/// throughout; only its transform and a rounded mask change, so the lyrics
/// and the Metal background are never laid out at in-between sizes.
///
/// The drag is a UIKit recognizer measured in window coordinates: the surface
/// itself moves under the finger, so its own coordinates cannot be used.
@MainActor
private final class CoverZoomMotion: NSObject, UIGestureRecognizerDelegate {
    private weak var surface: UIView?
    private let requestDismiss: () -> Void
    private let mask = UIView()
    private var animator: UIViewPropertyAnimator?
    private var fadeAnimator: UIViewPropertyAnimator?
    private var pan: UIPanGestureRecognizer?
    /// Normalized release velocity for the next close, set by a dismissing drag.
    private var pendingCloseVelocity: CGFloat = 0
    private var dragStart: CGFloat = 0

    private static let dragCornerRadius: CGFloat = 36
    private static let dragMinimumScale: CGFloat = 0.86

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    init(surface: UIView, requestDismiss: @escaping () -> Void) {
        self.surface = surface
        self.requestDismiss = requestDismiss
        super.init()
        mask.backgroundColor = .black
        mask.layer.cornerCurve = .continuous
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.isEnabled = false
        surface.addGestureRecognizer(pan)
        self.pan = pan
    }

    func invalidate() {
        animator?.stopAnimation(true)
        animator = nil
        fadeAnimator?.stopAnimation(true)
        fadeAnimator = nil
        if let pan { pan.view?.removeGestureRecognizer(pan) }
        pan = nil
    }

    // MARK: Open / close

    func open(completion: @escaping () -> Void) {
        guard let surface else { completion(); return }
        surface.layoutIfNeeded()
        // The player takes the handle drag and the close from its first frame:
        // both interrupt the open, so the transition ends for the presenter now
        // rather than when the spring finally settles.
        defer {
            pan?.isEnabled = true
            completion()
        }
        if reduceMotion {
            run(UIViewPropertyAnimator(duration: 0.2, curve: .easeInOut) { surface.alpha = 1 }) { position in
                if position == .end { self.settleOpen() }
            }
            return
        }
        apply(collapsedGeometry(of: surface), to: surface)
        surface.alpha = 0
        // The player covers the mini player within the first few frames, so
        // the grow reads as one surface rather than a fade over a scale.
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            surface.alpha = 1
        }
        // Response-based like the iOS 18 zoom: a soft start, no hard stop.
        let animator = UIViewPropertyAnimator(
            duration: 0,
            timingParameters: Self.spring(response: 0.5, dampingFraction: 0.94)
        )
        animator.addAnimations { self.apply(.expanded(surface.bounds), to: surface) }
        run(animator) { position in
            if position == .end { self.settleOpen() }
        }
    }

    func close(completion: @escaping () -> Void) {
        guard let surface else { completion(); return }
        pan?.isEnabled = false
        let velocity = pendingCloseVelocity
        pendingCloseVelocity = 0
        animator?.stopAnimation(true)
        animator = nil
        if reduceMotion {
            run(UIViewPropertyAnimator(duration: 0.2, curve: .easeInOut) { surface.alpha = 0 }) { _ in
                completion()
            }
            return
        }
        if surface.mask == nil { installMask(on: surface, geometry: .expanded(surface.bounds)) }
        let target = collapsedGeometry(of: surface)
        let animator = UIViewPropertyAnimator(
            duration: 0,
            timingParameters: Self.spring(response: 0.42, dampingFraction: 1, velocity: velocity)
        )
        animator.addAnimations { self.apply(target, to: surface) }
        guard target.fades else {
            run(animator) { _ in completion() }
            return
        }
        // Cross-fade into the mini player as the shrink lands. The fade, not
        // the spring's long settling tail, ends the transition.
        var finished = false
        let finish = { [weak self] in
            guard !finished else { return }
            finished = true
            self?.animator?.stopAnimation(true)
            self?.animator = nil
            self?.fadeAnimator = nil
            completion()
        }
        let fade = UIViewPropertyAnimator(duration: 0.2, controlPoint1: CGPoint(x: 0.42, y: 0),
                                          controlPoint2: CGPoint(x: 1, y: 1)) { surface.alpha = 0 }
        fade.addCompletion { _ in finish() }
        fadeAnimator = fade
        run(animator) { _ in finish() }
        fade.startAnimation(afterDelay: velocity > 1 ? 0.1 : 0.16)
    }

    /// A spring described like SwiftUI's `.spring(response:dampingFraction:)`.
    /// UIKit derives the duration from it, so the motion never stops abruptly.
    private static func spring(response: CGFloat, dampingFraction: CGFloat,
                               velocity: CGFloat = 0) -> UISpringTimingParameters {
        let stiffness = pow(2 * .pi / response, 2)
        let damping = 4 * .pi * dampingFraction / response
        return UISpringTimingParameters(mass: 1, stiffness: stiffness, damping: damping,
                                        initialVelocity: CGVector(dx: velocity, dy: velocity))
    }

    private func settleOpen() {
        guard let surface else { return }
        surface.transform = .identity
        surface.alpha = 1
        surface.mask = nil
        pan?.isEnabled = true
    }

    private func run(_ animator: UIViewPropertyAnimator,
                     completion: @escaping (UIViewAnimatingPosition) -> Void) {
        self.animator = animator
        animator.addCompletion { [weak self] position in
            if self?.animator === animator { self?.animator = nil }
            completion(position)
        }
        animator.startAnimation()
    }

    // MARK: Geometry

    private struct Geometry {
        var transform: CGAffineTransform
        /// Visible part of the surface, in its own (untransformed) bounds.
        var maskFrame: CGRect
        var cornerRadius: CGFloat
        var fades = false

        static func expanded(_ bounds: CGRect) -> Geometry {
            Geometry(transform: .identity, maskFrame: bounds, cornerRadius: 0)
        }
    }

    /// The surface scaled to the mini player's width, centered on it, and
    /// masked to a strip of the mini player's height. Without a visible mini
    /// player it slides off the bottom edge instead.
    private func collapsedGeometry(of surface: UIView) -> Geometry {
        let bounds = surface.bounds
        guard let window = surface.window,
              let zoomSource = NowPlayingZoomSource.source(within: window.bounds),
              bounds.width > 0 else {
            return Geometry(
                transform: CGAffineTransform(translationX: 0, y: bounds.height),
                maskFrame: bounds,
                cornerRadius: 0
            )
        }
        // The surface fills the window, so window and surface centers agree.
        let source = zoomSource.frame
        let center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        let scale = max(0.05, source.width / bounds.width)
        let height = min(bounds.height, source.height / scale)
        let radius = zoomSource.cornerRadius / scale
        return Geometry(
            transform: CGAffineTransform(translationX: source.midX - center.x, y: source.midY - center.y)
                .scaledBy(x: scale, y: scale),
            maskFrame: CGRect(x: 0, y: bounds.midY - height / 2, width: bounds.width, height: height),
            cornerRadius: radius,
            fades: true
        )
    }

    private func dragGeometry(of surface: UIView, translation: CGFloat) -> Geometry {
        let bounds = surface.bounds
        let progress = min(1, max(0, translation) / max(1, bounds.height))
        let scale = 1 - (1 - Self.dragMinimumScale) * progress
        let radius = Self.dragCornerRadius * min(1, translation / 40)
        return Geometry(
            transform: CGAffineTransform(translationX: 0, y: max(0, translation))
                .scaledBy(x: scale, y: scale),
            maskFrame: bounds,
            cornerRadius: max(0, radius) / scale
        )
    }

    private func installMask(on surface: UIView, geometry: Geometry) {
        mask.frame = geometry.maskFrame
        mask.layer.cornerRadius = geometry.cornerRadius
        surface.mask = mask
    }

    private func apply(_ geometry: Geometry, to surface: UIView) {
        if surface.mask == nil { surface.mask = mask }
        surface.transform = geometry.transform
        mask.frame = geometry.maskFrame
        mask.layer.cornerRadius = geometry.cornerRadius
    }

    // MARK: Drag

    /// Only drags that start on the handle row and head downward close the
    /// player; elsewhere drags stay with lyrics and controls.
    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer, let surface else { return false }
        let velocity = pan.velocity(in: surface.window)
        guard velocity.y > abs(velocity.x) else { return false }
        let inset = surface.safeAreaInsets
        let height = surface.bounds.height - inset.top - inset.bottom
        let handleInset = UIDevice.current.userInterfaceIdiom == .pad
            ? NowPlayingSplitGeometry.verticalInset(height: height)
            : NowPlayingPresentationMetrics.indicatorTopSpacing
        return pan.location(in: surface).y <= inset.top + handleInset + 44
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let surface else { return }
        // Window coordinates do not move with the surface under the finger.
        let translation = pan.translation(in: surface.window).y
        switch pan.state {
        case .began:
            // May interrupt the open; the drag continues from full size.
            animator?.stopAnimation(true)
            animator = nil
            surface.alpha = 1
            dragStart = translation
            if !reduceMotion { installMask(on: surface, geometry: .expanded(surface.bounds)) }
        case .changed:
            let distance = max(0, translation - dragStart)
            if reduceMotion {
                surface.alpha = 1 - min(1, distance / max(1, surface.bounds.height))
            } else {
                apply(dragGeometry(of: surface, translation: distance), to: surface)
            }
        case .ended, .cancelled, .failed:
            let distance = max(0, translation - dragStart)
            let velocity = pan.state == .ended ? pan.velocity(in: surface.window).y : 0
            if pan.state == .ended, NowPlayingPresentationMetrics.shouldDismiss(
                translation: distance,
                predictedTranslation: distance + velocity * 0.25
            ) {
                pendingCloseVelocity = closeVelocity(of: surface, velocity: velocity)
                requestDismiss()
            } else {
                springBack(surface, velocity: velocity)
            }
        default:
            break
        }
    }

    /// UIKit springs take velocity relative to the distance left to travel.
    private func closeVelocity(of surface: UIView, velocity: CGFloat) -> CGFloat {
        guard velocity > 0 else { return 0 }
        let current = surface.transform.ty
        let target = collapsedGeometry(of: surface).transform.ty
        let remaining = target - current
        guard abs(remaining) > 1 else { return 0 }
        return min(8, max(0, velocity / remaining))
    }

    private func springBack(_ surface: UIView, velocity: CGFloat) {
        if reduceMotion {
            run(UIViewPropertyAnimator(duration: 0.2, curve: .easeOut) { surface.alpha = 1 }) { _ in
                self.settleOpen()
            }
            return
        }
        let remaining = surface.transform.ty
        let relative = remaining > 1 ? min(8, max(0, -velocity / remaining)) : 0
        let animator = UIViewPropertyAnimator(
            duration: 0,
            timingParameters: Self.spring(response: 0.38, dampingFraction: 0.86, velocity: relative)
        )
        animator.addAnimations { self.apply(.expanded(surface.bounds), to: surface) }
        run(animator) { position in
            if position == .end { self.settleOpen() }
        }
    }
}

/// Before iOS 18 SwiftUI inherits UIKit's rotation animation and interpolates
/// the whole player's layout from the old size to the new one, so lyrics and
/// controls are drawn at in-between sizes and clipped while the screen turns.
/// While this flag is set the cover drops that inherited animation: the player
/// takes its final layout at once and turns with the window, like UIKit views.
@MainActor
enum CoverRotation {
    static let didEnd = Notification.Name("CoverRotationDidEnd")
    /// Counted, so a turn that starts before the previous one finishes keeps
    /// the flag set until both have ended.
    private static var active = 0
    static var isActive: Bool { active > 0 }

    static func begin() { active += 1 }

    static func end() {
        guard active > 0 else { return }
        active -= 1
        if active == 0 { NotificationCenter.default.post(name: didEnd, object: nil) }
    }
}

/// Before iOS 18 the cover's window bounds turn through in-between sizes while
/// its content already has the final layout, and the transparent cover would
/// show the page underneath at the corners. This embedded controller receives
/// the system's rotation callbacks and, for the length of the rotation only,
/// puts a snapshot of the player's own background behind the cover, scaled to
/// fill a square on the screen's long side. UIKit keeps it centered, so it
/// covers both orientations without being resized or rendered a second time.
private struct CoverRotationBackdrop: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private var backdrop: UIView?
        private var coverSurface: UIView? {
            var root: UIViewController = self
            while let parent = root.parent { root = parent }
            return root.view
        }

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func viewWillTransition(to size: CGSize,
                                         with coordinator: UIViewControllerTransitionCoordinator) {
            // Set before super: UIKit resizes the cover right after this call.
            CoverRotation.begin()
            showBackdrop()
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: { [weak self] _ in
                // The cover already has its final layout, but UIKit also gives
                // the cover and the native views inside it (such as the Metal
                // background) frame animations from the old size. Drop them:
                // the content keeps its final size and only the cover's center
                // follows the turning window, so everything stays centered.
                guard let surface = self?.coverSurface else { return }
                Self.settle(surface)
                DispatchQueue.main.async { Self.settle(surface) }
            }) { [weak self] _ in
                CoverRotation.end()
                self?.hideBackdrop()
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            backdrop?.removeFromSuperview()
            backdrop = nil
        }

        private func showBackdrop() {
            guard let surface = coverSurface, let container = surface.superview,
                  let background = Self.firstView(of: FluidBackgroundNativeView.self, in: surface),
                  background.bounds.width > 0, background.bounds.height > 0,
                  let snapshot = background.snapshotView(afterScreenUpdates: false) else { return }
            backdrop?.removeFromSuperview()
            let screen = container.window?.screen.bounds.size ?? UIScreen.main.bounds.size
            let side = max(screen.width, screen.height)
            let square = UIView(frame: CGRect(x: 0, y: 0, width: side, height: side))
            square.center = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
            square.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin,
                                       .flexibleTopMargin, .flexibleBottomMargin]
            square.backgroundColor = .black
            square.isUserInteractionEnabled = false
            square.accessibilityElementsHidden = true
            // Aspect-fill the square with the current background.
            let scale = side / min(background.bounds.width, background.bounds.height)
            snapshot.center = CGPoint(x: side / 2, y: side / 2)
            snapshot.transform = CGAffineTransform(scaleX: scale, y: scale)
            square.addSubview(snapshot)
            container.insertSubview(square, belowSubview: surface)
            backdrop = square
        }

        private func hideBackdrop() {
            guard let square = backdrop else { return }
            backdrop = nil
            UIView.animate(withDuration: 0.15, animations: { square.alpha = 0 }) { _ in
                square.removeFromSuperview()
            }
        }

        private static func settle(_ surface: UIView) {
            surface.layer.removeAnimation(forKey: "bounds.size")
            surface.layer.removeAnimation(forKey: "bounds.origin")
            func settleDescendants(of layer: CALayer) {
                for child in layer.sublayers ?? [] {
                    for key in ["position", "bounds.size", "bounds.origin", "anchorPoint"] {
                        child.removeAnimation(forKey: key)
                    }
                    settleDescendants(of: child)
                }
            }
            settleDescendants(of: surface.layer)
        }

        private static func firstView<T: UIView>(of type: T.Type, in root: UIView) -> T? {
            if let match = root as? T { return match }
            for child in root.subviews {
                if let match = firstView(of: type, in: child) { return match }
            }
            return nil
        }
    }
}

public struct IOSMainWindow: View {
    @Environment(\.scenePhase) private var scenePhase
    // The root observes neither the player nor its chrome flags, so playback
    // updates (buffering, quality, lyrics, queue, volume) do not re-diff the
    // entire iOS/iPadOS tree, and opening or closing the player leaves the tab
    // view alone: a pass that reconfigured it would hand UIKit a fresh, empty
    // mini player accessory mid-zoom, and the player would grow out of, or
    // land back with a flash in place of, the mini player. What follows the
    // flags reads them in the `PlayerChrome…` modifiers below.
    private var player: PlayerService { PlayerService.shared }
    @StateObject private var account = AccountStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var toasts = ToastCenter.shared
    @StateObject private var updater = IOSUpdater.shared
    @StateObject private var artworkStore = NowPlayingArtworkStore()
    @State private var pendingPlayerDestination: (() -> Void)?
    @State private var destinationRouter = DestinationRouter()
    @State private var loginRouter = ActionRouter()
    @Namespace private var nowPlayingTransition
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// A turned iPhone swaps the tab bar for `LandscapeChromeBar`.
    private var isPhoneLandscape: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && verticalSizeClass == .compact
    }

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    @State private var selectedTab: IOSTab = .home
    /// The tab the iOS 16–25 tab stack is moved to. Only the push animates; the pages
    /// themselves change at once, so nothing inside them drifts.
    @State private var pagerTab: IOSTab = .home
    /// The tab being pushed out while the next is pushed in (iOS 16–25 tab stack).
    @State private var leavingTab: IOSTab?
    @State private var slideCount = 0
    /// The iOS 26 TabView's own selection. A plain `@State` binding, like the one 0.1.4
    /// gave it: with the computed `tabSelection` the Now Playing zoom lost the mini
    /// player as its source (see `iOS26TabInterface`).
    @State private var nativeTab: IOSTab = .home
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showLogin = false
    @State private var homePath: [Destination] = []
    @State private var searchPath: [Destination] = []
    @State private var libraryPath: [Destination] = []
    @State private var iPadPath: [Destination] = []

    public init() {}

    private static func applyWindowStyle(_ appearance: AppAppearance) {
        let style: UIUserInterfaceStyle = switch appearance {
        case .auto: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { window.overrideUserInterfaceStyle = style }
        }
    }

    public var body: some View {
        presentationRoot
            .environment(\.nowPlayingTransitionNamespace, nowPlayingTransition)
            .modifier(PlayerChromeGate { showsNowPlaying in
                OfflinePlaybackAlert(player: player, onDownloads: { openDestination(.downloaded) }, enabled: !showsNowPlaying)
            })
            .modifier(PlayerChromeGate { MeteredDownloadAlert(enabled: !$0) })
            .modifier(AddToPlaylistPresentation())
            .environmentObject(player)
            .environmentObject(account)
        .onChange(of: account.sessionRevision) { _ in
            homePath = []; searchPath = []; libraryPath = []; iPadPath = []
        }
            .environmentObject(settings)
            .environmentObject(toasts)
            .environmentObject(artworkStore)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearance.colorScheme)
            // `.preferredColorScheme(nil)` does not reliably hand a fixed theme
            // back to the system; set the windows' own style too.
            .onAppear { Self.applyWindowStyle(settings.appearance) }
            .onChange(of: settings.appearance) { Self.applyWindowStyle($0) }
            .environment(\.openLogin, loginRouter.action { showLogin = true })
            .environment(\.openDestination, destinationRouter.action(openDestination))
            .modifier(PlaybackLifecycle())
            .modifier(PluginInterfaceHost())
            .modifier(SpotifyWebStageModifier())
            .modifier(PlayerChromeGate { ScreenAwake(enabled: settings.keepNowPlayingAwake && $0) })
            .task {
                // Prepare independently of authentication/download setup and page transitions.
                _ = await ArtworkFlowRenderer.prepared()
            }
            .task {
                await DownloadManager.shared.start()
                await account.bootstrap()
                if settings.autoCheckUpdates {
                    IOSUpdater.shared.check(interactive: false)
                }
            }
            .task(id: needsSharedArtwork) {
                artworkStore.setArtworkNeeded(needsSharedArtwork)
            }
            .sheet(isPresented: $updater.showSheet) {
                IOSUpdaterSheet()
            }
            .loginSheet(isPresented: $showLogin)
            .modifier(FirstLaunchOnboarding())
            .modifier(PlayerChromeTopOverlay(toasts: toasts))
            .animation(.spring(duration: 0.3), value: toasts.current)
    }

    /// The player loads its own artwork; the shared copy serves the ambient background.
    private var needsSharedArtwork: Bool {
        settings.showMainWindowAmbientBackground
    }

    @ViewBuilder
    private var presentationRoot: some View {
        if #available(iOS 18.0, *) {
            zoomNowPlayingRoot
        } else {
            coverNowPlayingRoot
        }
    }

    @available(iOS 18.0, *)
    private var zoomNowPlayingRoot: some View {
        appContent
            .modifier(PlayerChromeCover(style: .fullScreen, onDismiss: finishPlayerDismissal) { isPresented in
                systemNowPlayingPresentation(isPresented: isPresented)
                    .navigationTransition(
                        .zoom(
                            sourceID: NowPlayingTransitionID.surface,
                            in: nowPlayingTransition
                        )
                    )
            })
    }

    @ViewBuilder
    private func systemNowPlayingPresentation(isPresented: Binding<Bool>) -> some View {
        if #available(iOS 16.4, *) {
            nowPlayingPresentation(isPresented: isPresented)
                .presentationBackground(.clear)
        } else {
            nowPlayingPresentation(isPresented: isPresented)
        }
    }

    /// iOS 16–17 present the player over the full screen through UIKit, so the
    /// system owns sizing, safe areas and rotation while the page stays in
    /// place underneath. The system zoom transition is iOS 18+, so the cover
    /// zooms out of the mini player and closes by handle drag on its own.
    private var coverNowPlayingRoot: some View {
        appContent
            .modifier(PlayerChromeCover(style: .overFullScreen, onDismiss: finishPlayerDismissal) { isPresented in
                systemNowPlayingPresentation(isPresented: isPresented)
                    .transaction { transaction in
                        guard CoverRotation.isActive else { return }
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
                    .background(CoverRotationBackdrop())
                    // A UIKit presentation does not inherit this tree's environment.
                    .environment(\.nowPlayingTransitionNamespace, nowPlayingTransition)
                    .environmentObject(player)
                    .environmentObject(account)
                    .environmentObject(settings)
                    .environmentObject(toasts)
                    .environmentObject(artworkStore)
                    .tint(Theme.accent)
                    .preferredColorScheme(settings.appearance.colorScheme)
                    .environment(\.openLogin, loginRouter.action { showLogin = true })
                    .environment(\.openDestination, destinationRouter.action(openDestination))
                    // iPadOS 16 does not keep scenePhase current inside a
                    // UIKit-presented host; pass the window's own phase.
                    .environment(\.scenePhase, scenePhase)
            })
    }

    private func openPlayerDestination(_ destination: Destination) {
        guard player.showNowPlaying else {
            openDestination(destination)
            return
        }
        pendingPlayerDestination = { openDestination(destination) }
        player.showNowPlaying = false
    }

    private func finishPlayerDismissal() {
        // Only when a destination waits: writing even `nil` to this closure
        // state re-renders the window as the zoom lands (see `player` above).
        guard let destination = pendingPlayerDestination else { return }
        pendingPlayerDestination = nil
        destination()
    }

    @ViewBuilder
    private var appContent: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            if #available(iOS 26.0, *) {
                NativeIPadRoot(path: $iPadPath)
            } else {
                LegacyIPadRoot(path: $iPadPath)
            }
        } else {
            tabInterface
                .overlay {
                    let path = binding(for: selectedTab)
                    Group {
                        if let page = PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue) {
                            PhoneCoverFlow(page: page,
                                           previous: path.wrappedValue.isEmpty ? nil
                                               : PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue.dropLast()),
                                           onBack: path.wrappedValue.isEmpty ? nil : { slide(forward: false) { _ = path.wrappedValue.popLast() } },
                                           current: coverFlowShortcut(path: path.wrappedValue),
                                           onShortcut: applyShortcut,
                                           onLeaveShortcut: openShortcut,
                                           pageAfter: coverFlowPage(after:))
                                .transition(coverFlowTransition)
                        }
                    }
                    // Cover Flow is pushed over ordinary pages as it comes and goes, as the pages below are.
                    .animation(reduceMotion ? AppAnimation.standard : AppAnimation.PageSlide.animation,
                               value: PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue) != nil)
                }
                .overlay {
                    if isPhoneLandscape {
                        // Above Cover Flow, so the bar and the back button stay put while it is
                        // pushed in and out; while a row is up they act through it.
                        ZStack {
                            Color.clear
                            // Like the portrait tab bar, the tab stays marked on pages pushed below it.
                            LandscapeChromeBar(current: coverFlowShortcut(path: binding(for: selectedTab).wrappedValue) ?? .tab(selectedTab),
                                               transitionNamespace: nowPlayingTransition,
                                               onSelect: selectLandscapeShortcut)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                            landscapeBackButton
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                        .ignoresSafeArea()
                    }
                }
                .overlay {
                    if settings.showMainWindowAmbientBackground {
                        MainWindowAmbientBackground(
                            colors: artworkStore.colors,
                            intensity: settings.mainWindowAmbientBackgroundIntensity
                        )
                        .ignoresSafeArea()
                    }
                }
        }
    }

    private func nowPlayingPresentation(
        isPresented: Binding<Bool>,
        showsDismissIndicator: Bool = true
    ) -> some View {
        IOSNowPlayingPresentation(
            isPresented: isPresented,
            showsDismissIndicator: showsDismissIndicator,
            deferDismissCompletion: { pendingPlayerDestination = $0 }
        ) {
            NowPlayingView(onOpenDestination: openPlayerDestination, backgroundColorScheme: resolvedColorScheme)
                .environmentObject(player)
                .environmentObject(account)
                .environmentObject(settings)
        }
        .modifier(NowPlayingLoginPresenter())
        // The cover sits above the root overlay, so it shows toasts itself.
        .modifier(ToastOverlay())
    }

    @ViewBuilder
    private var tabInterface: some View {
        Group {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                iOS26TabInterface
            } else {
                customTabInterface
            }
            #else
            customTabInterface
            #endif
        }
        .modifier(MiniPlayerAccessoryModifier(
            transitionNamespace: nowPlayingTransition,
            isEnabled: !isPhoneLandscape
        ))
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(.never)
            // Turned, the tab bar gives way to `LandscapeChromeBar`. Neither is done with
            // modifiers on the tabs themselves (`.toolbar(_:for: .tabBar)`,
            // `.safeAreaInset`): with those in place the bar's bottom accessory stopped
            // being found as the Now Playing zoom source, so the player grew out of, and
            // shrank back into, the middle of the screen.
            .contentMargins(.bottom, isPhoneLandscape ? LandscapeChromeBar.height : 0)
            .background(NativeTabBarVisibility(hidesBar: isPhoneLandscape))
    }

    @available(iOS 26.0, *)
    private var iOS26TabView: some View {
        TabView(selection: $nativeTab) {
            Tab("推荐", systemImage: "house", value: .home) {
                tabStack(.home) { HomeView() }
            }
            // A regular tab: the search field lives in the page, not the bar,
            // and the 精选 playlist shelves sit under it.
            Tab("探索", systemImage: "safari", value: .search) {
                tabStack(.search) { SearchView(query: "").id(account.sessionRevision) }
            }
            Tab(value: .library) {
                tabStack(.library) { LibraryView(showLogin: $showLogin) }
            } label: {
                Label {
                    Text("音乐库")
                } icon: {
                    Image(uiImage: LibraryStackIcon.tabBarImage)
                }
            }
        }
        // A tap on the bar goes through `tabSelection`, so it still pushes the pages;
        // changes made from code (the landscape bar, Cover Flow) are mirrored back.
        .onChange(of: nativeTab) { tab in
            if tab != selectedTab { tabSelection.wrappedValue = tab }
        }
        .onChange(of: selectedTab) { tab in
            if nativeTab != tab { nativeTab = tab }
        }
    }
    #endif

    private var customTabInterface: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { proxy in
                // Far enough that a page pushed aside shows nothing, safe areas included.
                let width = proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing
                ZStack {
                    page(.home, width: width) { tabStack(.home) { HomeView() } }
                    page(.search, width: width) { tabStack(.search) { SearchView(query: "").id(account.sessionRevision) } }
                    page(.library, width: width) { tabStack(.library) { LibraryView(showLogin: $showLogin) } }
                }
            }
            // Changes made under Cover Flow's own row push follow at once.
            .onChange(of: selectedTab) { pagerTab = $0 }

            if !isPhoneLandscape {
                GlassTabBar(items: IOSTab.barItems, selection: tabSelection, onReselect: popToRoot)
                    .frame(height: Theme.Layout.FloatingChrome.tabBarHeight)
                    .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
                    .padding(.bottom, Theme.Layout.FloatingChrome.bottomMargin)
            }
        }
    }

    /// With the title bar hidden in landscape, pages below the root still need a way back.
    @ViewBuilder
    private var landscapeBackButton: some View {
        let path = binding(for: selectedTab)
        if !path.wrappedValue.isEmpty {
            Button {
                if isCoverFlowUp, let back = CoverFlowControls.shared.back { return back() }
                slide(forward: false) { _ = path.wrappedValue.popLast() }
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")
            .padding(.leading, LandscapeChromeBar.sideInset)
            .padding(.top, 6)
        }
    }

    private func coverFlowShortcut(path: [Destination]) -> LandscapeShortcut? {
        guard let last = path.last else { return .tab(selectedTab) }
        guard selectedTab == .library, path.count == 1 else { return nil }
        let shortcut = LandscapeShortcut.library(last)
        return LandscapeShortcut.trailing.contains(shortcut) ? shortcut : nil
    }

    /// A Cover Flow row is up: it handles the bar's buttons itself.
    private var isCoverFlowUp: Bool {
        isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
    }

    private func selectLandscapeShortcut(_ shortcut: LandscapeShortcut) {
        if isCoverFlowUp, let select = CoverFlowControls.shared.select { return select(shortcut) }
        openShortcut(shortcut)
    }

    /// The landscape bar's buttons, pushing the next page in from the side the
    /// buttons' order points to. Between two Cover Flow rows the row pushes itself
    /// (`PhoneCoverFlow.select`).
    private func openShortcut(_ shortcut: LandscapeShortcut) {
        let order = LandscapeShortcut.leading + LandscapeShortcut.trailing
        let from = coverFlowShortcut(path: binding(for: selectedTab).wrappedValue).flatMap { order.firstIndex(of: $0) } ?? 0
        slide(forward: (order.firstIndex(of: shortcut) ?? 0) >= from) { applyShortcut(shortcut) }
    }

    /// The Cover Flow row a shortcut would lead to, as `applyShortcut` leaves the paths.
    private func coverFlowPage(after shortcut: LandscapeShortcut) -> PhoneCoverFlow.Page? {
        switch shortcut {
        case .tab(let tab):
            let poppedToRoot = tab == .library || tab == selectedTab
            return PhoneCoverFlow.Page(tab: tab, path: poppedToRoot ? [] : binding(for: tab).wrappedValue)
        case .library(let destination):
            return PhoneCoverFlow.Page(tab: .library, path: [destination])
        }
    }

    // MARK: - Pushing pages

    /// The tab bars select through here, so every switch pushes left or right.
    private var tabSelection: Binding<IOSTab> {
        Binding(get: { selectedTab }, set: { tab in
            guard tab != selectedTab else { return }
            // Native tab taps have already swapped the pages by now; the push still runs.
            slide(forward: Self.order(of: tab) > Self.order(of: selectedTab), tapped: true) { selectedTab = tab }
        })
    }

    private static func order(of tab: IOSTab) -> Int {
        IOSTab.barItems.firstIndex { $0.tab == tab } ?? 0
    }

    /// Landscape Cover Flow comes in from the side the next page does, and leaves towards
    /// the other. The bar above it stays put.
    private var coverFlowTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        // Coming in, and going back to an ordinary page, Cover Flow pushes its own picture
        // with Core Animation (`PhoneCoverFlow.enter`, `PhoneCoverFlow.exit`).
        return .asymmetric(
            insertion: .identity,
            removal: .modifier(active: CoverFlowPush(phase: 1, leaving: true), identity: CoverFlowPush(phase: 0, leaving: true)))
    }

    /// Makes a change of page as a push from one side: tabs, landscape shortcuts and
    /// Cover Flow coming or going all move the same way, with the same timing.
    /// `tapped`: the native tab bar chose the tab itself, before this runs.
    private func slide(forward: Bool, tapped: Bool = false, _ change: @escaping () -> Void) {
        PageSlideDirection.forward = forward
        PageSlideDirection.leavingForward = forward
        let from = selectedTab
        leavingTab = from
        // A tab chosen from code (the landscape bar): the native tab view would fade the
        // pages over each other, so the shown page is covered with its own picture first.
        var prepared: NativeTabPush.Prepared?
        if #available(iOS 26.0, *), !reduceMotion, !tapped { prepared = NativeTabPush.prepare() }
        let coverFlowBefore = isCoverFlowUp
        change()
        guard selectedTab != from else {
            prepared?.cancel()
            leavingTab = nil
            return settle()
        }
        if #available(iOS 26.0, *), !reduceMotion {
            let tabForward = Self.order(of: selectedTab) > Self.order(of: from)
            // A page under Cover Flow is never shown in landscape: not the one it covered,
            // nor the one it is coming in over, which the tab view swaps in some frames
            // before Cover Flow's own push catches up.
            if let prepared {
                prepared.run(forward: tabForward, tab: Self.order(of: selectedTab),
                             hidesOld: coverFlowBefore, hidesNew: isCoverFlowUp)
            } else { NativeTabPush.push(forward: tabForward) }
        }
        withAnimation(reduceMotion ? nil : AppAnimation.PageSlide.animation) { pagerTab = selectedTab }
        settle()

        func settle() {
            slideCount += 1
            let count = slideCount
            // Well after the push has ended, so nothing still moving reads the reset.
            DispatchQueue.main.asyncAfter(deadline: .now() + AppAnimation.PageSlide.duration + 0.3) {
                guard count == slideCount else { return }
                leavingTab = nil
                PageSlideDirection.forward = true
            }
        }
    }

    private func applyShortcut(_ shortcut: LandscapeShortcut) {
        switch shortcut {
        case .tab(let tab):
            if tab == .library || selectedTab == tab { popToRoot(tab) }
            selectedTab = tab
        case .library(let destination):
            if destination == .cloud && !account.hasAuthCookie {
                showLogin = true
                return
            }
            selectedTab = .library
            libraryPath = [destination]
        }
    }

    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home: homePath = []
        case .search: searchPath = []
        case .library: libraryPath = []
        }
    }

    private func openDestination(_ destination: Destination) {
        player.showNowPlaying = false
        if UIDevice.current.userInterfaceIdiom == .pad {
            iPadPath.appendIfNotCurrent(destination)
            return
        }

        let path = binding(for: selectedTab)
        var destinations = path.wrappedValue
        destinations.appendIfNotCurrent(destination)
        path.wrappedValue = destinations
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        NavigationStack(path: binding(for: tab)) {
            content()
                .appDestinations()
        }
        // The title bar goes too; `landscapeBackButton` stands in for its back button.
        .environment(\.phoneLandscapeChrome, isPhoneLandscape)
    }

    /// Every tab stays mounted. The shown one sits in place and the others wait off to
    /// the side their bar item lies on, so a switch pushes one out as the next comes in.
    @ViewBuilder
    private func page<Content: View>(
        _ tab: IOSTab,
        width: CGFloat,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let isShown = pagerTab == tab
        let side: CGFloat = Self.order(of: tab) < Self.order(of: pagerTab) ? -1 : 1
        content()
            // Pages keep their last rows clear of the landscape bar.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isPhoneLandscape { Color.clear.frame(height: LandscapeChromeBar.height) }
            }
            .offset(x: isShown ? 0 : side * width)
            // A tab passing behind the two in motion stays out of sight.
            .opacity(isShown || leavingTab == tab ? 1 : 0)
            .allowsHitTesting(selectedTab == tab)
            .zIndex(isShown ? 1 : 0)
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        switch tab {
        case .home: return $homePath
        case .search: return $searchPath
        case .library: return $libraryPath
        }
    }
}

/// The native tab view (iOS 26) swaps its pages with no motion. A system push
/// transition on the view holding the pages slides the next one in over the same
/// time and curve as everything else, while the floating tab bar stays put.
/// Used on iOS 26, where the native tab view holds the pages.
@MainActor
enum NativeTabPush {
    /// A tab tapped in the native bar: the swap is still to be drawn, and a system push
    /// transition on the page container animates it.
    static func push(forward: Bool) {
        guard let container = pageContainer() else { return }
        let transition = CATransition()
        transition.type = .push
        transition.subtype = forward ? .fromRight : .fromLeft
        transition.duration = AppAnimation.PageSlide.duration
        transition.timingFunction = AppAnimation.PageSlide.timing
        container.layer.add(transition, forKey: "coda.tabPush")
    }

    /// A tab chosen from code. The native tab view fades the two pages over each other,
    /// which no push on top can hide, so this one is done by hand: the shown page's
    /// picture covers the swap and moves out, the container brings the next page in,
    /// and the tab view's own fade is dropped.
    @MainActor
    final class Prepared {
        private let controller: UITabBarController
        private let container: UIView
        private let picture: UIView?

        init(controller: UITabBarController, container: UIView, picture: UIView?) {
            self.controller = controller
            self.container = container
            self.picture = picture
        }

        func cancel() { picture?.removeFromSuperview() }

        /// The tab view puts the next page in place only once SwiftUI has built it, some
        /// frames later. The picture keeps the old page up until then; the push starts
        /// with the swap, together with Cover Flow, which comes in the same update.
        func run(forward: Bool, tab index: Int, hidesOld: Bool, hidesNew: Bool) {
            if hidesOld { picture?.isHidden = true }
            var waited = 0
            func check() {
                let shown = controller.selectedIndex == index
                    && controller.selectedViewController?.viewIfLoaded?.isDescendant(of: container) == true
                if shown || waited > 60 { return start(forward: forward, hidesNew: hidesNew) }
                waited += 1
                DispatchQueue.main.async(execute: check)
            }
            check()
        }

        private func start(forward: Bool, hidesNew: Bool) {
            let width = container.bounds.width
            let side: CGFloat = forward ? 1 : -1
            let duration = AppAnimation.PageSlide.duration
            CATransaction.begin()
            if hidesNew {
                let hide = CABasicAnimation(keyPath: "opacity")
                hide.fromValue = 0
                hide.toValue = 0
                // Until Cover Flow, a little behind, has covered it.
                hide.duration = duration + 0.3
                container.layer.add(hide, forKey: "coda.tabHide")
            }
            CATransaction.setCompletionBlock { [picture] in picture?.removeFromSuperview() }
            let incoming = CABasicAnimation(keyPath: "transform.translation.x")
            incoming.fromValue = side * width
            incoming.toValue = 0
            incoming.isAdditive = true
            incoming.duration = duration
            incoming.timingFunction = AppAnimation.PageSlide.timing
            container.layer.add(incoming, forKey: "coda.tabPush")
            NativeTabPush.dropFades(in: container, depth: 4)
            if let picture {
                let outgoing = CABasicAnimation(keyPath: "transform.translation.x")
                outgoing.fromValue = 0
                outgoing.toValue = -side * width
                outgoing.duration = duration
                outgoing.timingFunction = AppAnimation.PageSlide.timing
                outgoing.fillMode = .forwards
                outgoing.isRemovedOnCompletion = false
                picture.layer.add(outgoing, forKey: "coda.tabPush")
            }
            CATransaction.commit()
            // The tab view starts its fade as SwiftUI hands it the selection, in this pass
            // or the next; drop it in both.
            let container = container
            DispatchQueue.main.async {
                NativeTabPush.dropFades(in: container, depth: 4)
                DispatchQueue.main.async { NativeTabPush.dropFades(in: container, depth: 4) }
            }
        }
    }

    static func prepare() -> Prepared? {
        guard let (controller, container) = pages(), let host = container.superview else { return nil }
        let picture = container.snapshotView(afterScreenUpdates: false)
        if let picture {
            picture.frame = container.frame
            picture.isUserInteractionEnabled = false
            host.insertSubview(picture, aboveSubview: container)
        }
        return Prepared(controller: controller, container: container, picture: picture)
    }

    /// Removes cross-fades only: opacity animations and transitions, not the page's own motion.
    fileprivate static func dropFades(in view: UIView, depth: Int) {
        let layer = view.layer
        for key in layer.animationKeys() ?? [] where !key.hasPrefix("coda.") {
            guard let animation = layer.animation(forKey: key) else { continue }
            if animation is CATransition || (animation as? CAPropertyAnimation)?.keyPath == "opacity" {
                layer.removeAnimation(forKey: key)
            }
        }
        guard depth > 0 else { return }
        for subview in view.subviews { dropFades(in: subview, depth: depth - 1) }
    }

    /// The tab bar controller's child holding the pages (`UITransitionView`), beside the
    /// tab bar's own. Found by layout, not by the shown page: by the time the selection
    /// reaches SwiftUI the next page is chosen but not yet added, and the swap is still
    /// to be drawn, which is what the push animates.
    private static func pageContainer() -> UIView? { pages()?.container }

    private static func pages() -> (controller: UITabBarController, container: UIView)? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter(\.isKeyWindow)
        for window in windows {
            guard let controller = tabBarController(in: window.rootViewController) else { continue }
            let container = controller.view.subviews.first { view in
                !view.isHidden && view.bounds.size == controller.view.bounds.size
                    && !controller.tabBar.isDescendant(of: view)
            }
            return container.map { (controller, $0) }
        }
        return nil
    }

    private static func tabBarController(in controller: UIViewController?) -> UITabBarController? {
        guard let controller else { return nil }
        if let tabs = controller as? UITabBarController { return tabs }
        for child in controller.children {
            if let tabs = tabBarController(in: child) { return tabs }
        }
        return nil
    }
}

/// Holds off auto-lock while `enabled`. Reapplied on activation so nothing
/// that touched the app-wide flag in between can leave it out of step.
/// Applies a modifier that depends on whether the player is shown, observing
/// the flag here rather than in `IOSMainWindow.body` (see its `player`).
private struct PlayerChromeGate<Gated: ViewModifier>: ViewModifier {
    @ObservedObject private var chrome = PlayerChromeState.shared
    let gated: (_ showsNowPlaying: Bool) -> Gated

    func body(content: Content) -> some View {
        content.modifier(gated(chrome.showNowPlaying))
    }
}

/// The player's cover, bound to `PlayerChromeState` here so presenting and
/// dismissing it re-renders only this modifier, not the window.
private struct PlayerChromeCover<Cover: View>: ViewModifier {
    enum Style { case fullScreen, overFullScreen }

    @ObservedObject private var chrome = PlayerChromeState.shared
    let style: Style
    let onDismiss: () -> Void
    @ViewBuilder let cover: (_ isPresented: Binding<Bool>) -> Cover

    @ViewBuilder
    func body(content: Content) -> some View {
        switch style {
        case .fullScreen:
            content.fullScreenCover(isPresented: $chrome.showNowPlaying, onDismiss: onDismiss) {
                cover($chrome.showNowPlaying)
            }
        case .overFullScreen:
            content.background(
                OverFullScreenCover(isPresented: $chrome.showNowPlaying, onDismiss: onDismiss) {
                    cover($chrome.showNowPlaying)
                }
            )
        }
    }
}

/// Toasts and the hand-off banner over the window, hidden while the player is up.
private struct PlayerChromeTopOverlay: ViewModifier {
    @ObservedObject private var chrome = PlayerChromeState.shared
    @ObservedObject var toasts: ToastCenter

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if !chrome.showNowPlaying, let toast = toasts.current {
                        ToastView(toast: toast)
                            .frame(maxWidth: 460)
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if !chrome.hasCurrentTrack {
                        PlaybackHandoffBanner()
                    }
                }
                .padding(.top, 8)
            }
            .animation(.spring(duration: 0.35), value: chrome.hasCurrentTrack)
    }
}

private struct ScreenAwake: ViewModifier {
    let enabled: Bool
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear { apply(enabled) }
            .onDisappear { apply(false) }
            .onChange(of: enabled) { apply($0) }
            .onChange(of: scenePhase) { phase in
                if phase == .active { apply(enabled) }
            }
    }

    private func apply(_ awake: Bool) {
        UIApplication.shared.isIdleTimerDisabled = awake
    }
}

private enum NowPlayingTransitionID {
    static let surface = "now-playing-surface"
}

/// Login requested from the player must be presented by the player itself:
/// the main window is already presenting its full-screen cover on iOS 18+.
/// Keeping this state here also makes cancellation return to the same player.
private struct NowPlayingLoginPresenter: ViewModifier {
    @State private var showLogin = false
    @State private var loginRouter = ActionRouter()

    func body(content: Content) -> some View {
        content
            .environment(\.openLogin, loginRouter.action { showLogin = true })
            .loginSheet(isPresented: $showLogin)
    }
}

// MARK: - Mini player bar for iOS

#if compiler(>=6.2)
/// Shows or hides the system tab bar through its `UITabBarController`, from outside the
/// `TabView`, so the tabs carry no `.toolbar(_:for: .tabBar)` (see `iOS26TabInterface`).
/// Also keeps the mini player's glass in step with the bar's (`TabAccessoryGlassSync`).
@available(iOS 26.0, *)
private struct NativeTabBarVisibility: UIViewRepresentable {
    let hidesBar: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.hidesBar = hidesBar
        probe.apply()
    }

    final class Probe: UIView {
        var hidesBar = false
        private let glassSync = TabAccessoryGlassSync()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        func apply() {
            guard window != nil else { return glassSync.stop() }
            // At launch this view arrives before the tab bar controller does, so the
            // sync keeps looking for it by itself; launched turned, the bar hides once found.
            glassSync.start { [weak self] in self?.updatedTabBarController() }
            updatedTabBarController()
        }

        @discardableResult
        private func updatedTabBarController() -> UITabBarController? {
            guard let tabs = window?.rootViewController.flatMap(Self.tabBarController) else { return nil }
            if tabs.isTabBarHidden != hidesBar { tabs.setTabBarHidden(hidesBar, animated: false) }
            return tabs
        }

        private static func tabBarController(in controller: UIViewController) -> UITabBarController? {
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children {
                if let tabs = tabBarController(in: child) { return tabs }
            }
            return nil
        }
    }
}

/// The color of the tab bar's own (unselected) titles right now: black, or white
/// while the bar sits over something dark. The mini player above it uses the same.
@MainActor
private final class TabBarInk: ObservableObject {
    static let shared = TabBarInk()
    /// Nil until the bar's titles have been found.
    @Published fileprivate(set) var isLight: Bool?

    var color: Color? { isLight.map { $0 ? .white : .black } }
}

/// Over dark content iOS gives the container holding both the tab bar and the
/// accessory a dark style. The bar keeps its own titles out of that until its glass
/// really is dark; the accessory has no such exception, so its content turned white
/// beside black titles. This copies the bar's title color to `TabBarInk` for the mini
/// player's content, and gives the accessory's glass the matching style.
@available(iOS 26.0, *)
@MainActor
private final class TabAccessoryGlassSync {
    private weak var tabs: UITabBarController?
    private var locate: (() -> UITabBarController?)?
    private weak var label: UILabel?
    private var registration: (any UITraitChangeRegistration)?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    func start(locating locate: @escaping () -> UITabBarController?) {
        self.locate = locate
        if observers.isEmpty {
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stop() }
                },
                center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.resume() }
                },
            ]
        }
        resume()
    }

    deinit {
        timer?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Trait changes report a switch at once. The bar also rebuilds its titles,
    /// which ends that registration silently, so a slow check finds the new ones.
    private func resume() {
        guard locate != nil else { return }
        refresh()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.refresh() }
        }
        timer.tolerance = 0.1
        // Common modes: the bar switches while the page is being scrolled.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        // Off screen (turned, or under a full-screen player) the last color stands.
        if tabs == nil { tabs = locate?() }
        guard let tabs, !tabs.isTabBarHidden, tabs.tabBar.window != nil else { return }
        if label.map({ !Self.isPlainTitle($0) }) ?? true {
            guard let found = Self.plainTitle(in: tabs.tabBar) else { return }
            if let label, let registration { label.unregisterForTraitChanges(registration) }
            label = found
            registration = found.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UILabel, _) in
                self?.refresh()
            }
        }
        guard let label, let white = Self.gray(of: label) else { return }
        let isLight = white > 0.5
        let ink = TabBarInk.shared
        if ink.isLight != isLight {
            #if DEBUG
            RunLog.info(.app, "[玻璃] 标签栏文字灰度 \(white)，样式 \(label.traitCollection.userInterfaceStyle.rawValue)，播放条文字改为\(isLight ? "白" : "黑")，播放条玻璃\(accessoryGlass.map { String(describing: type(of: $0)) } ?? "未找到")")
            #endif
            withAnimation(.easeInOut(duration: 0.25)) { ink.isLight = isLight }
        }
        let style: UIUserInterfaceStyle = isLight ? .dark : .light
        if let glass = accessoryGlass, glass.overrideUserInterfaceStyle != style {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                glass.overrideUserInterfaceStyle = style
            }
        }
    }

    /// The accessory's outermost own view, which its glass sits in: the last one
    /// on the way up that does not hold the tab bar as well.
    private var accessoryGlass: UIView? {
        guard let tabs, let content = tabs.bottomAccessory?.contentView, content.window != nil else { return nil }
        var view = content
        while let parent = view.superview, parent !== tabs.view, !tabs.tabBar.isDescendant(of: parent) {
            view = parent
        }
        // Reached the window without meeting the tab bar: not a hierarchy we know.
        return view is UIWindow ? nil : view
    }

    private static func plainTitle(in view: UIView) -> UILabel? {
        for child in view.subviews where !child.isHidden {
            if let label = child as? UILabel, isPlainTitle(label) { return label }
            if let label = plainTitle(in: child) { return label }
        }
        return nil
    }

    private static func isPlainTitle(_ label: UILabel) -> Bool {
        label.window != nil && !label.isHidden && label.text?.isEmpty == false && gray(of: label) != nil
    }

    /// How light the title is drawn, or nil for the selected one in the accent color.
    private static func gray(of label: UILabel) -> CGFloat? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard let color = label.textColor?.resolvedColor(with: label.traitCollection),
              color.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              max(red, green, blue) - min(red, green, blue) < 0.12 else { return nil }
        return (red + green + blue) / 3
    }
}

#endif

/// Docks the mini player above the tab bar on every release: the same bar and, from
/// iOS 18 on, the same system zoom into the player. iOS 26 holds it as the tab bar's own
/// accessory and gives it Liquid Glass; before that the app places it over `GlassTabBar`,
/// on the system material.
private struct MiniPlayerAccessoryModifier: ViewModifier {
    let transitionNamespace: Namespace.ID
    /// Off while the phone is turned: `LandscapeChromeBar` carries the mini player.
    let isEnabled: Bool

    /// Always attached so the TabView keeps its identity: adding the
    /// accessory later would rebuild every tab on first playback.
    ///
    /// Nothing here may change when the player opens or closes: a different
    /// accessory value makes SwiftUI hand UIKit a fresh, still empty accessory
    /// view in that update, and the zoom, finding no source in it, grows out
    /// of the middle of the screen. The same happens when any tab's root view
    /// differs on each body pass (see `SettingsDestinationRouting` in LibraryView.swift).
    ///
    /// As in MeloX, a turned phone has no accessory content at all on iOS 26.0,
    /// which has no `isEnabled:`; otherwise its zoom source would share its ID
    /// with `LandscapeChromeBar`'s while out of sight.
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) { accessory }
        } else if #available(iOS 26.0, *) {
            content.tabViewBottomAccessory {
                if isEnabled { accessory }
            }
        } else {
            docked(content)
        }
        #else
        docked(content)
        #endif
    }

    private func docked(_ content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if isEnabled {
                IOSMiniPlayerBar(presentation: .legacyOverlay, transitionNamespace: transitionNamespace)
                    .frame(height: Theme.Layout.FloatingChrome.miniPlayerHeight)
                    .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
                    .padding(.bottom, Theme.Layout.FloatingChrome.bottomMargin
                        + Theme.Layout.FloatingChrome.tabBarHeight + Theme.Layout.FloatingChrome.barSpacing)
            }
        }
    }

    /// No `colorScheme` override: the content takes the tab bar's title color, which
    /// Liquid Glass switches to stay legible over what scrolls beneath (white over
    /// a dark artist hero, black otherwise); see `TabAccessoryGlassSync`.
    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var accessory: some View {
        IOSMiniPlayerAccessory(transitionNamespace: transitionNamespace)
    }
    #endif
}

#if compiler(>=6.2)
@available(iOS 26.0, *)
private struct IOSMiniPlayerAccessory: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let transitionNamespace: Namespace.ID
    @ObservedObject private var ink = TabBarInk.shared

    var body: some View {
        IOSMiniPlayerBar(presentation: presentation, ink: ink.color)
            .nowPlayingTransitionSource(in: transitionNamespace)
    }

    private var presentation: IOSMiniPlayerBar.Presentation {
        let placementIsInline = placement.map { $0 == .inline }
        return NowPlayingPresentationMetrics.shouldUseInlineMiniPlayerLayout(
            placementIsInline: placementIsInline
        ) ? .inlineAccessory : .bottomAccessory
    }
}
#endif

extension View {
    @ViewBuilder
    func nowPlayingTransitionSource(in namespace: Namespace.ID?) -> some View {
        if #available(iOS 26.0, *), let namespace {
            // Unclipped: a clip applies at rest too and would cut off the bar's shadow,
            // leaving Liquid Glass without an edge over a white page.
            matchedTransitionSource(id: NowPlayingTransitionID.surface, in: namespace)
        } else if #available(iOS 18.0, *), let namespace {
            // Without its shape the player lands square behind the material.
            // Every player bar is 52pt tall or has this corner radius.
            matchedTransitionSource(id: NowPlayingTransitionID.surface, in: namespace) {
                $0.clipShape(RoundedRectangle(cornerRadius: Theme.Layout.iPadChromeCornerRadius, style: .continuous))
            }
        } else {
            // Pre-18 the cover zooms out of the mini player by hand (see
            // CoverZoomMotion), so it needs the mini player's frame.
            modifier(NowPlayingZoomSourceReporter(cornerRadius: Theme.Layout.iPadChromeCornerRadius))
        }
    }
}

#endif
