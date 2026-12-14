import SwiftUI
#if os(macOS)
import AppKit
#endif

/// One material recipe for navigation and playback chrome on every platform.
/// Native Liquid Glass owns its lighting on OS 26+. Older systems use a live
/// backdrop material with a translucent face and directional edge highlights.
enum GlassSurfaceStyle {
    static let lightFaceOpacity = 0.10
    static let darkFaceOpacity = 0.14
    static let lightHighlightOpacity = 0.58
    static let darkHighlightOpacity = 0.28

    static func faceOpacity(dark: Bool) -> Double {
        dark ? darkFaceOpacity : lightFaceOpacity
    }

    static func highlightOpacity(dark: Bool) -> Double {
        dark ? darkHighlightOpacity : lightHighlightOpacity
    }
}

/// Fallback glass for systems without `glassEffect`. `light` is where the
/// pointer or finger is, in the surface's own coordinates; `glow` (0...1)
/// fades the spot and the edge lighting that follows it.
struct LegacyGlassBackground<S: Shape>: View {
    let shape: S
    var light: CGPoint?
    var glow: Double = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        surface
            .overlay {
                shape.fill((dark ? Color.black : .white)
                    .opacity(GlassSurfaceStyle.faceOpacity(dark: dark)))
            }
            .overlay {
                shape.fill(LinearGradient(
                    colors: [.white.opacity(dark ? 0.07 : 0.18), .white.opacity(0.01),
                             .black.opacity(dark ? 0.06 : 0.02)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay { spotlight(dark: dark) }
            .overlay {
                // Keep the edge inside the surface even for a capsule or circle.
                shape.stroke(LinearGradient(
                    colors: [.white.opacity(GlassSurfaceStyle.highlightOpacity(dark: dark)),
                             .white.opacity(dark ? 0.04 : 0.10),
                             .white.opacity(dark ? 0.14 : 0.30)],
                    startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
                    .clipShape(shape)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var surface: some View {
        #if os(macOS)
        // The fallback is used on macOS 15. A live backdrop across the
        // full-height floating sidebar makes native window transforms sample
        // and blur the desktop repeatedly, and AppKit's material is far more
        // diffused and grey than iOS's. Keep this surface self-contained.
        shape.fill(Color(nsColor: .windowBackgroundColor))
        #else
        shape.fill(.ultraThinMaterial)
        #endif
    }

    /// Light gathers under the touch and lights the nearby rim. Nothing is
    /// drawn at rest, so idle chrome costs no extra layers.
    @ViewBuilder
    private func spotlight(dark: Bool) -> some View {
        if let light, glow > 0.001 {
            GeometryReader { proxy in
                let size = proxy.size
                let radius = max(44, min(max(size.width, size.height), 260) * 0.55)
                ZStack {
                    shape.fill(RadialGradient(
                        colors: [.white.opacity((dark ? 0.16 : 0.30) * glow), .white.opacity(0)],
                        center: .init(x: light.x / max(size.width, 1), y: light.y / max(size.height, 1)),
                        startRadius: 0, endRadius: radius))
                    shape.stroke(RadialGradient(
                        colors: [.white.opacity((dark ? 0.55 : 0.90) * glow), .white.opacity(0)],
                        center: .init(x: light.x / max(size.width, 1), y: light.y / max(size.height, 1)),
                        startRadius: 0, endRadius: radius * 1.1), lineWidth: 1.5)
                        .clipShape(shape)
                }
            }
        }
    }
}

#if os(macOS)
@MainActor
private final class LegacyGlassHoverState: ObservableObject {
    @Published private(set) var light: CGPoint?
    @Published private(set) var hovering = false

    func update(point: CGPoint) {
        if !hovering { hovering = true }
        if let previous = light,
           hypot(point.x - previous.x, point.y - previous.y) < 8 {
            return
        }
        light = point
    }

    func end() {
        if hovering { hovering = false }
    }
}

private struct LegacyGlassInteractiveBackground<S: Shape>: View {
    let shape: S
    @ObservedObject var hover: LegacyGlassHoverState
    @ObservedObject var press: GlassPressMonitor

    private var glow: Double { press.pressed ? 1 : (hover.hovering ? 0.45 : 0) }

    var body: some View {
        LegacyGlassBackground(shape: shape, light: hover.light, glow: glow)
            .animation(.easeOut(duration: 0.18), value: glow)
    }
}
#endif

/// Liquid Glass reacts to touch: the control swells and squashes toward the
/// finger and its light follows it, then springs back. Older systems get the
/// same response here. Large chrome (sidebar, dock) only lets the light follow
/// the pointer; deforming a whole sidebar would read as a glitch.
struct LegacyGlassSurface<S: Shape>: ViewModifier {
    let shape: S
    let interactive: Bool

    #if os(macOS)
    @State private var hover = LegacyGlassHoverState()
    @State private var size: CGSize = .zero
    @StateObject private var press = GlassPressMonitor()
    private var pressed: Bool { press.pressed }
    private var stretch: CGSize { press.stretch }
    #else
    @State private var light: CGPoint?
    @State private var hovering = false
    @State private var size: CGSize = .zero
    @State private var pressed = false
    @State private var stretch: CGSize = .zero
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if !os(macOS)
    private var glow: Double { pressed ? 1 : (hovering ? 0.45 : 0) }
    #endif

    /// Only button-sized glass reacts to presses. Some interactive surfaces
    /// are whole panels with lists inside; those must not squash or track drags.
    private var respondsToPress: Bool {
        #if os(macOS)
        // On iOS 16–25 a zero-distance drag on a control inside a scroll view
        // can hold up scrolling; keep the press response to the pointer platform.
        return interactive && size.width > 0 && max(size.width, size.height) <= 160
        #else
        return false
        #endif
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(macOS)
        if interactive {
            content
                .background {
                    LegacyGlassInteractiveBackground(shape: shape, hover: hover, press: press)
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                .modifier(PressDeformation(active: respondsToPress && !reduceMotion, pressed: pressed, stretch: stretch))
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hover.update(point: point)
                        press.track(hovering: respondsToPress)
                    case .ended:
                        hover.end()
                        press.track(hovering: false)
                    }
                }
                .onDisappear {
                    hover.end()
                    press.track(hovering: false)
                }
        } else {
            content
                .background {
                    LegacyGlassBackground(shape: shape, light: nil, glow: 0)
                }
        }
        #else
        content
            .background {
                LegacyGlassBackground(shape: shape, light: light, glow: glow)
            }
        #endif
    }

    #if !os(macOS)
    private var pressTracking: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                light = value.location
                if !pressed { pressed = true }
                // A little give toward the drag, capped so it stays a squish.
                let limit: CGFloat = 0.06
                stretch = CGSize(width: max(-limit, min(limit, value.translation.width / 400)),
                                 height: max(-limit, min(limit, value.translation.height / 400)))
            }
            .onEnded { _ in
                pressed = false
                stretch = .zero
            }
    }
    #endif
}

#if os(macOS)
/// Follows the mouse button for glass the pointer is over. A gesture would do
/// the same, but this glass sits inside Button labels, and on macOS a
/// zero-distance drag there takes the click away from the Button. Window
/// events are observed and passed on unchanged, so the Button still acts.
@MainActor
final class GlassPressMonitor: ObservableObject {
    @Published private(set) var pressed = false
    @Published private(set) var stretch: CGSize = .zero
    private var monitor: Any?
    private var hovering = false
    private var origin: CGPoint?

    func track(hovering: Bool) {
        self.hovering = hovering
        if hovering { install() } else if !pressed { remove() }
    }

    private func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }
    }

    private func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        origin = nil
        if pressed { pressed = false }
        if stretch != .zero { stretch = .zero }
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            guard hovering else { return }
            origin = event.locationInWindow
            pressed = true
        case .leftMouseDragged:
            guard pressed, let origin else { return }
            // A little give toward the drag, capped so it stays a squish.
            // Window coordinates grow upward; the view's grow downward.
            let limit: CGFloat = 0.06
            stretch = CGSize(width: max(-limit, min(limit, (event.locationInWindow.x - origin.x) / 400)),
                             height: max(-limit, min(limit, (origin.y - event.locationInWindow.y) / 400)))
        case .leftMouseUp:
            guard pressed else { return }
            pressed = false
            stretch = .zero
            origin = nil
            if !hovering { remove() }
        default:
            break
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}
#endif

private struct PressDeformation: ViewModifier {
    let active: Bool
    let pressed: Bool
    let stretch: CGSize

    func body(content: Content) -> some View {
        if active {
            // Swell on press, then stretch along the drag while the cross axis
            // narrows, keeping the apparent volume roughly constant.
            let base: CGFloat = pressed ? 1.06 : 1
            let sx = base * (1 + abs(stretch.width) - abs(stretch.height) * 0.5)
            let sy = base * (1 + abs(stretch.height) - abs(stretch.width) * 0.5)
            content
                .scaleEffect(x: sx, y: sy)
                .offset(x: stretch.width * 60, y: stretch.height * 60)
                .animation(pressed ? .spring(response: 0.22, dampingFraction: 0.62)
                                   : .spring(response: 0.42, dampingFraction: 0.48), value: pressed)
                .animation(.interactiveSpring(response: 0.18, dampingFraction: 0.7), value: stretch)
        } else {
            content
        }
    }
}

/// Shape and spacing belong to the caller; lighting, contrast and accessibility
/// belong here so the sidebar, dock, back control and phone capsules stay in sync.
struct FloatingGlassSurface<S: Shape>: ViewModifier {
    let shape: S
    var interactive = false
    /// The player bar, which the system zoom lifts into the player. On iOS 18 it goes
    /// without the drawn shadow: the zoom only takes the glass, so the shadow would stay
    /// behind as an empty capsule, and a source wrapped around both is not found.
    var isZoomSource = false
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(macOS)
        if #unavailable(macOS 26.0) {
            content
                .compatGlass(interactive: interactive, in: shape)
                .clipShape(shape)
                .background {
                    StaticDropShadow(shape: shape,
                                     color: .black.opacity(colorScheme == .dark ? 0.22 : 0.09),
                                     radius: 12, y: 4)
                }
        } else {
            nativeSurface(content)
        }
        #else
        nativeSurface(content)
        #endif
    }

    private var isSystemZoomSource: Bool {
        if #available(iOS 18.0, *) { return isZoomSource }
        return false
    }

    @ViewBuilder
    private func nativeSurface(_ content: Content) -> some View {
        let shadow = Color.black.opacity(colorScheme == .dark ? 0.22 : 0.09)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            if interactive {
                content.compatGlass(interactive: true, in: shape)
                    .shadow(color: shadow, radius: 12, y: 4)
            } else {
                content.compatGlass(in: shape)
                    .clipShape(shape)
                    .shadow(color: shadow, radius: 12, y: 4)
            }
        } else {
            // The legacy glass blurs whatever passes under it, so a shadow
            // taken from the glass itself was recomputed offscreen on every
            // frame of every scroll, across the whole sidebar and dock.
            content.compatGlass(interactive: interactive, in: shape)
                .clipShape(shape)
                .background {
                    if !isSystemZoomSource {
                        StaticDropShadow(shape: shape, color: shadow, radius: 12, y: 4)
                    }
                }
        }
        #else
        if #available(macOS 26.0, *), interactive {
            content.compatGlass(interactive: true, in: shape)
                .shadow(color: shadow, radius: 12, y: 4)
        } else {
            content.compatGlass(interactive: interactive, in: shape)
                .clipShape(shape)
                .shadow(color: shadow, radius: 12, y: 4)
        }
        #endif
    }
}

/// A circular icon-only floating glass control (back, Cover Flow toggle, settings).
/// Always installs an explicit circular hit shape after the glass surface so
/// iPadOS 16 finger touches hit the whole disc instead of only the glyph strokes.
struct FloatingGlassCircleButton: View {
    let systemImage: String
    let label: LocalizedStringKey
    var diameter: CGFloat = FloatingGlassCircleButton.defaultDiameter
    var iconSize: CGFloat = FloatingGlassCircleButton.defaultIconSize
    var tint: Color? = nil
    var accessibilityID: String? = nil
    let action: () -> Void

    static var defaultDiameter: CGFloat {
        #if os(macOS)
        36
        #else
        44
        #endif
    }

    static var defaultIconSize: CGFloat {
        #if os(macOS)
        15
        #else
        18
        #endif
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
                .frame(width: diameter, height: diameter)
                .modifier(FloatingGlassSurface(shape: Circle(), interactive: true))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .modifier(OptionalAccessibilityID(id: accessibilityID))
        #if os(macOS)
        .help(label)
        #endif
    }
}

private struct OptionalAccessibilityID: ViewModifier {
    let id: String?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}

/// A shape's drop shadow without the shape, drawn once as a bitmap. It costs
/// nothing per frame, whatever moves above or below it.
private struct StaticDropShadow<S: Shape>: View {
    let shape: S
    let color: Color
    let radius: CGFloat
    let y: CGFloat

    var body: some View {
        // The bitmap must hold the blur's full reach past the shape.
        let margin = radius * 2 + abs(y)
        ZStack {
            shape.fill(.black).shadow(color: color, radius: radius, y: y)
            // Only the outside shows: the glass above stays as translucent as before.
            shape.fill(.black).blendMode(.destinationOut)
        }
        .compositingGroup()
        .padding(margin)
        .drawingGroup()
        .padding(-margin)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Floating chrome over scrolling content must own every touch inside its
    /// outline. The legacy glass material ignores hits, and on iOS 16/17 a bare
    /// hit shape still lets UIKit lists underneath receive the tap, so an empty
    /// gesture claims the gaps between controls. Apply it to a control
    /// container, never inside a Button's label, where it would win over the
    /// Button's own action.
    func blocksTouchPassThrough(in shape: some Shape) -> some View {
        background {
            shape.fill(Color.clear)
                .contentShape(shape)
                .onTapGesture {}
                #if os(iOS)
                // Before iOS 18 the root hosting view can return the page's
                // nested hosting view from UIKit hit testing even where
                // SwiftUI chrome sits on top, so a tap on a chrome Button also
                // reaches the row underneath. A real UIView behind the chrome
                // ends UIKit hit testing here; the chrome's SwiftUI controls
                // still receive the touch through their own hosting view.
                .background(UIKitTouchBarrier())
                #endif
                .accessibilityHidden(true)
        }
    }
}

#if os(iOS)
private struct UIKitTouchBarrier: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif
