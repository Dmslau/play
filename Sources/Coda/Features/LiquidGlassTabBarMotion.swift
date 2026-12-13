import MetalKit
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Spring Physics

/// Second-order spring integrator matching the reference Liquid Glass Floating Tab Bar
/// (`liquid-glass-floating-tabbar.swift`), stepped at 240 Hz sub-steps for frame-rate independence.
struct LiquidGlassSpring {
    var x: Double
    var v: Double = 0
    var target: Double
    var k: Double
    var c: Double

    init(_ x: Double, k: Double, c: Double) {
        self.x = x
        self.target = x
        self.k = k
        self.c = c
    }

    mutating func step(_ dt: Double) {
        let a = -k * (x - target) - c * v
        v += a * dt
        x += v * dt
    }

    var isSettled: Bool {
        abs(x - target) < 0.0005 && abs(v) < 0.0005
    }

    mutating func snap(to value: Double) {
        x = value
        target = value
        v = 0
    }
}

private func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }

// MARK: - Physics Engine

/// Drives the wide-screen navigation capsule's selection lens, velocity-based squash/stretch,
/// lift magnification, and bar swell using the exact spring, timing, and easing parameters
/// from the reference implementation.
///
/// Intentionally publishes zero per-frame SwiftUI state so touch tracking and 60/120 fps
/// Metal rendering run completely free of SwiftUI body re-evaluations.
@MainActor
final class LiquidGlassTabBarEngine: ObservableObject {
    /// Reference spring constants (preserved verbatim).
    enum Tuning {
        static let selectionRestStiffness: Double = 230
        static let selectionRestDamping: Double = 22
        static let selectionDragStiffness: Double = 420
        static let selectionDragDamping: Double = 30
        static let liftStiffness: Double = 340
        static let liftDamping: Double = 27
        static let tapLiftTarget: Double = 0.6
        /// Reference tap pulse duration: (2.12 -> 2.30) and (2.70 -> 2.88) = 0.18s.
        static let tapLiftHoldDuration: Double = 0.18
        static let dragOvershoot: Double = 0.12
        static let subStepRate: Double = 240
    }

    var sel = LiquidGlassSpring(0, k: Tuning.selectionRestStiffness, c: Tuning.selectionRestDamping)
    var lift = LiquidGlassSpring(0, k: Tuning.liftStiffness, c: Tuning.liftDamping)
    /// Cross-capsule presence (0 when the active shortcut lives in the opposite capsule, 1 here).
    var presence = LiquidGlassSpring(0, k: Tuning.liftStiffness, c: Tuning.liftDamping)

    private(set) var itemCount: Int = 1
    private(set) var touching = false
    var reduceMotion = false

    private var hasInitializedSelection = false
    private var lastSelectedIndex: Int?
    private var tapLiftReleaseTime: Double?
    private var touchDownTime: Double = 0
    private var touchDownPoint: CGPoint = .zero
    private var hasDragged = false
    private var lastTimestamp: Double?
    private var needsDraw = true

    /// Wakes the attached `MTKView` when paused. Never resets `lastTimestamp` while already running.
    var onWake: (() -> Void)?

    func configure(itemCount: Int, selectedIndex: Int?, reduceMotion: Bool) {
        self.itemCount = max(1, itemCount)
        self.reduceMotion = reduceMotion
        syncSelection(selectedIndex)
    }

    func syncSelection(_ selectedIndex: Int?) {
        guard !touching else { return }
        if !hasInitializedSelection {
            hasInitializedSelection = true
            lastSelectedIndex = selectedIndex
            if let index = selectedIndex {
                sel.snap(to: Double(index))
                presence.snap(to: 1)
            } else {
                presence.snap(to: 0)
            }
            lift.snap(to: 0)
            wake()
            return
        }

        guard selectedIndex != lastSelectedIndex else { return }
        let previous = lastSelectedIndex
        lastSelectedIndex = selectedIndex

        if let index = selectedIndex {
            let target = Double(index)
            if reduceMotion {
                sel.snap(to: target)
                presence.snap(to: 1)
                lift.snap(to: 0)
            } else if previous == nil {
                // Entering from the opposite capsule: land directly at the new slot and fade in.
                sel.k = Tuning.selectionRestStiffness
                sel.c = Tuning.selectionRestDamping
                sel.snap(to: target)
                presence.target = 1
            } else {
                // Moving within the same capsule (e.g. Cover Flow swipe or keyboard shortcut).
                sel.k = Tuning.selectionRestStiffness
                sel.c = Tuning.selectionRestDamping
                sel.target = target
                presence.target = 1
                if abs(sel.x - target) > 0.25 && tapLiftReleaseTime == nil {
                    triggerTapLift(at: CACurrentMediaTime())
                }
            }
        } else {
            presence.target = 0
            tapLiftReleaseTime = nil
            lift.target = 0
        }
        wake()
    }

    func tabIndex(forLocalX x: CGFloat, innerInset: CGFloat, cellWidth: CGFloat) -> Double {
        guard cellWidth > 0 else { return 0 }
        return Double((x - innerInset) / cellWidth - 0.5)
    }

    func down(localPoint: CGPoint, innerInset: CGFloat, cellWidth: CGFloat, now: Double) {
        let maxIdx = Double(max(0, itemCount - 1))
        let clamped = min(maxIdx, max(0, tabIndex(forLocalX: localPoint.x, innerInset: innerInset, cellWidth: cellWidth)))
        touching = true
        hasDragged = false
        touchDownTime = now
        touchDownPoint = localPoint
        tapLiftReleaseTime = nil

        if presence.x < 0.05 && presence.target < 0.5 {
            // Finger pressed a capsule that didn't hold the pill yet: pop the lens up under the finger.
            sel.snap(to: clamped)
        }
        presence.target = 1

        if reduceMotion {
            sel.snap(to: clamped.rounded())
            lift.snap(to: 0)
        } else {
            lift.target = 1
            sel.k = Tuning.selectionDragStiffness
            sel.c = Tuning.selectionDragDamping
            sel.target = clamped
        }
        wake()
    }

    func move(localPoint: CGPoint, innerInset: CGFloat, cellWidth: CGFloat) {
        guard touching else { return }
        if !hasDragged && hypot(localPoint.x - touchDownPoint.x, localPoint.y - touchDownPoint.y) > 6 {
            hasDragged = true
        }
        let maxIdx = Double(max(0, itemCount - 1))
        let raw = tabIndex(forLocalX: localPoint.x, innerInset: innerInset, cellWidth: cellWidth)
        if reduceMotion {
            sel.snap(to: min(maxIdx, max(0, raw)).rounded())
        } else {
            sel.target = min(maxIdx + Tuning.dragOvershoot, max(-Tuning.dragOvershoot, raw))
        }
        wake()
    }

    /// Completes a touch gesture and returns the landed index plus whether the user dragged.
    func up(localPoint: CGPoint, innerInset: CGFloat, cellWidth: CGFloat, now: Double) -> (index: Int, didDrag: Bool)? {
        guard touching else { return nil }
        touching = false
        let didDrag = hasDragged
        let maxIdx = max(0, itemCount - 1)
        let raw = tabIndex(forLocalX: localPoint.x, innerInset: innerInset, cellWidth: cellWidth)
        let targetIndex = min(maxIdx, max(0, Int(raw.rounded())))
        lastSelectedIndex = targetIndex

        if reduceMotion {
            sel.snap(to: Double(targetIndex))
            lift.snap(to: 0)
            presence.snap(to: 1)
        } else {
            sel.k = Tuning.selectionRestStiffness
            sel.c = Tuning.selectionRestDamping
            sel.target = Double(targetIndex)
            let elapsed = now - touchDownTime
            if !didDrag && elapsed < Tuning.tapLiftHoldDuration {
                // Preserve the reference tap pulse (0.6 lift for 0.18s) so quick taps still
                // produce the signature liquid magnifier hop.
                lift.target = Tuning.tapLiftTarget
                tapLiftReleaseTime = touchDownTime + Tuning.tapLiftHoldDuration
            } else {
                tapLiftReleaseTime = nil
                lift.target = 0
            }
        }
        wake()
        return (targetIndex, didDrag)
    }

    func cancel(selectedIndex: Int?) {
        guard touching else { return }
        touching = false
        tapLiftReleaseTime = nil
        lift.target = 0
        sel.k = Tuning.selectionRestStiffness
        sel.c = Tuning.selectionRestDamping
        if let index = selectedIndex {
            sel.target = Double(index)
            presence.target = 1
        } else {
            presence.target = 0
        }
        wake()
    }

    /// Called by the renderer ONLY when resuming from `isPaused == true`, so the first
    /// rendered frame advances by one clean frame interval without a stale multi-second `dt`.
    func prepareForResume(frameInterval: Double) {
        lastTimestamp = CACurrentMediaTime() - frameInterval
    }

    func update(_ now: Double) {
        if let releaseAt = tapLiftReleaseTime, now >= releaseAt {
            tapLiftReleaseTime = nil
            lift.target = 0
        }

        guard let last = lastTimestamp else {
            lastTimestamp = now
            return
        }
        var dt = now - last
        lastTimestamp = now
        if dt <= 0 { return }
        dt = min(dt, 0.1)

        let steps = max(1, Int((dt * Tuning.subStepRate).rounded(.up)))
        let h = dt / Double(steps)
        for _ in 0..<steps {
            sel.step(h)
            lift.step(h)
            presence.step(h)
        }
    }

    var isSettled: Bool {
        !touching
            && tapLiftReleaseTime == nil
            && sel.isSettled
            && lift.isSettled
            && presence.isSettled
            && !needsDraw
    }

    func markDrawn() {
        needsDraw = false
    }

    func wake() {
        needsDraw = true
        onWake?()
    }

    private func triggerTapLift(at now: Double) {
        lift.target = Tuning.tapLiftTarget
        tapLiftReleaseTime = now + Tuning.tapLiftHoldDuration
    }
}

// MARK: - Native Touch / Pointer Surface

/// Direct UIKit / AppKit touch & drag surface over the capsule. Routes pointer events
/// straight to `LiquidGlassTabBarEngine` at full display/digitizer rate with zero SwiftUI
/// view re-evaluations during drag, native cancellation handling, and solid iOS 16 hit testing.
struct LiquidGlassTabBarTouchSurface: PlatformViewRepresentable {
    let engine: LiquidGlassTabBarEngine
    let itemTitles: [String]
    let selectedIndex: Int?
    let innerInset: CGFloat
    let cellWidth: CGFloat
    let onCommitIndex: (Int, Bool) -> Void

    #if os(iOS)
    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        update(view)
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        update(view)
    }

    private func update(_ view: TouchView) {
        view.engine = engine
        view.selectedIndex = selectedIndex
        view.innerInset = innerInset
        view.cellWidth = cellWidth
        view.onCommitIndex = onCommitIndex
    }

    final class TouchView: UIView {
        weak var engine: LiquidGlassTabBarEngine?
        var selectedIndex: Int?
        var innerInset: CGFloat = 4
        var cellWidth: CGFloat = 48
        var onCommitIndex: ((Int, Bool) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            isMultipleTouchEnabled = false
            isExclusiveTouch = true
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first, let engine else { return }
            engine.down(
                localPoint: touch.location(in: self),
                innerInset: innerInset,
                cellWidth: cellWidth,
                now: CACurrentMediaTime()
            )
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first, let engine else { return }
            engine.move(
                localPoint: touch.location(in: self),
                innerInset: innerInset,
                cellWidth: cellWidth
            )
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first, let engine else { return }
            if let result = engine.up(
                localPoint: touch.location(in: self),
                innerInset: innerInset,
                cellWidth: cellWidth,
                now: CACurrentMediaTime()
            ) {
                onCommitIndex?(result.index, result.didDrag)
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            engine?.cancel(selectedIndex: selectedIndex)
        }
    }
    #else
    func makeNSView(context: Context) -> MouseView {
        let view = MouseView()
        update(view)
        return view
    }

    func updateNSView(_ view: MouseView, context: Context) {
        update(view)
    }

    private func update(_ view: MouseView) {
        view.engine = engine
        view.selectedIndex = selectedIndex
        view.innerInset = innerInset
        view.cellWidth = cellWidth
        view.onCommitIndex = onCommitIndex
        view.updateToolTips(titles: itemTitles)
    }

    final class MouseView: NSView {
        weak var engine: LiquidGlassTabBarEngine?
        var selectedIndex: Int?
        var innerInset: CGFloat = 4
        var cellWidth: CGFloat = 48
        var onCommitIndex: ((Int, Bool) -> Void)?

        private var cachedToolTipKey: (titles: [String], inset: CGFloat, cell: CGFloat, height: CGFloat)?
        private var tipTitles: [String] = []

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { false }
        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        func updateToolTips(titles: [String]) {
            tipTitles = titles
            refreshToolTipsIfNeeded()
        }

        override func layout() {
            super.layout()
            refreshToolTipsIfNeeded()
        }

        private func refreshToolTipsIfNeeded() {
            guard bounds.height > 1 else { return }
            if let cached = cachedToolTipKey,
               cached.titles == tipTitles,
               cached.inset == innerInset,
               cached.cell == cellWidth,
               cached.height == bounds.height {
                return
            }
            cachedToolTipKey = (tipTitles, innerInset, cellWidth, bounds.height)
            removeAllToolTips()
            for (index, _) in tipTitles.enumerated() {
                let rect = CGRect(
                    x: innerInset + cellWidth * CGFloat(index),
                    y: 0,
                    width: cellWidth,
                    height: bounds.height
                )
                addToolTip(rect, owner: self, userData: UnsafeMutableRawPointer(bitPattern: index + 1))
            }
        }

        @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag,
                        point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
            let index = Int(bitPattern: data) - 1
            guard tipTitles.indices.contains(index) else { return "" }
            return tipTitles[index]
        }

        override func mouseDown(with event: NSEvent) {
            guard let engine else { return }
            let point = convert(event.locationInWindow, from: nil)
            engine.down(
                localPoint: point,
                innerInset: innerInset,
                cellWidth: cellWidth,
                now: CACurrentMediaTime()
            )
        }

        override func mouseDragged(with event: NSEvent) {
            guard let engine else { return }
            let point = convert(event.locationInWindow, from: nil)
            engine.move(
                localPoint: point,
                innerInset: innerInset,
                cellWidth: cellWidth
            )
        }

        override func mouseUp(with event: NSEvent) {
            guard let engine else { return }
            let point = convert(event.locationInWindow, from: nil)
            if let result = engine.up(
                localPoint: point,
                innerInset: innerInset,
                cellWidth: cellWidth,
                now: CACurrentMediaTime()
            ) {
                onCommitIndex?(result.index, result.didDrag)
            }
        }
    }
    #endif
}

// MARK: - Metal View Bridge

struct LiquidGlassTabBarOverlay: PlatformViewRepresentable {
    static let bleedX: CGFloat = 36
    static let bleedTop: CGFloat = 28
    static let bleedBottom: CGFloat = 26

    let engine: LiquidGlassTabBarEngine
    let icons: [String]
    let barSize: CGSize
    let innerInset: CGFloat
    let cellWidth: CGFloat
    let iconSize: CGFloat
    let libraryIconSize: CGFloat
    let isDark: Bool

    func makeCoordinator() -> LiquidGlassTabBarRenderer {
        LiquidGlassTabBarRenderer(engine: engine)
    }

    #if os(iOS)
    func makeUIView(context: Context) -> MTKView { makeMetalView(coordinator: context.coordinator) }
    func updateUIView(_ view: MTKView, context: Context) { updateMetalView(view, coordinator: context.coordinator) }
    #else
    func makeNSView(context: Context) -> MTKView { makeMetalView(coordinator: context.coordinator) }
    func updateNSView(_ view: MTKView, context: Context) { updateMetalView(view, coordinator: context.coordinator) }
    #endif

    private func makeMetalView(coordinator: LiquidGlassTabBarRenderer) -> MTKView {
        let view = PassthroughMTKView(frame: .zero, device: coordinator.device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        #if os(iOS)
        view.contentScaleFactor = UIScreen.main.scale
        view.autoResizeDrawable = true
        view.preferredFramesPerSecond = max(60, min(120, UIScreen.main.maximumFramesPerSecond))
        view.isOpaque = false
        view.backgroundColor = .clear
        view.layer.isOpaque = false
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        #else
        view.preferredFramesPerSecond = max(60, min(120, NSScreen.main?.maximumFramesPerSecond ?? 60))
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = CGColor.clear
        #endif
        view.delegate = coordinator
        coordinator.attach(view: view)
        updateMetalView(view, coordinator: coordinator)
        return view
    }

    private func updateMetalView(_ view: MTKView, coordinator: LiquidGlassTabBarRenderer) {
        coordinator.updateConfig(
            icons: icons,
            barSize: barSize,
            innerInset: innerInset,
            cellWidth: cellWidth,
            iconSize: iconSize,
            libraryIconSize: libraryIconSize,
            isDark: isDark
        )
    }
}

private final class PassthroughMTKView: MTKView {
    #if os(macOS)
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #else
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    #endif
}

// MARK: - Metal Shader

private let liquidGlassTabBarShader = #"""
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 position [[position]]; };

vertex VOut vmain(uint vid [[vertex_id]]) {
    VOut o;
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

struct U {
    float4 view;     // W, H, px per pt, s
    float4 bar;      // minX, minY, w, h
    float4 panel;    // cx, cy, hw, hh (animated bar capsule)
    float4 panelP;   // radius, tabPad, tabCount, dark
    float4 lens;     // cx, cy, hw, hh
    float4 lensP;    // la, mag, rest, selX
    float4 state;    // presence, 0, 0, 0
    float4 accent;   // r, g, b, 1
};

static float3 hx(uint h) {
    return float3(float((h >> 16) & 255u), float((h >> 8) & 255u), float(h & 255u)) / 255.0;
}

// Light and dark values blended by `dark` (0...1), which eases as the glass flips.
static float dk(float light, float darkV, float d) { return mix(light, darkV, d); }
static float3 dk(float3 light, float3 darkV, float d) { return mix(light, darkV, d); }

static float sdRR(float2 p, float2 c, float2 hs, float r) {
    r = min(r, min(hs.x, hs.y));
    float2 q = abs(p - c) - hs + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static float aa(float d, float px) { return clamp(0.5 - d * px, 0.0, 1.0); }

static float4 overPremul(float4 dst, float3 srcRGB, float srcA) {
    srcA = clamp(srcA, 0.0, 1.0);
    return float4(srcRGB * srcA + dst.rgb * (1.0 - srcA),
                  srcA + dst.a * (1.0 - srcA));
}

// Sample one tab icon from tabTex with the reference proximity scale (1 + 0.06 * near)
// and smooth accent tinting.
static float4 sampleTabIcon(float2 p, constant U &u, texture2d<float> tabT, sampler sm) {
    float tabPad = u.panelP.y;
    float count = max(1.0, u.panelP.z);
    float tabW = (u.bar.z - 2.0 * tabPad) / count;
    float i = clamp(floor((p.x - u.bar.x - tabPad) / tabW), 0.0, count - 1.0);
    float2 ci = float2(u.bar.x + tabPad + tabW * (i + 0.5), u.bar.y + u.bar.w * 0.5);
    float near = clamp(1.0 - abs(u.lensP.w - i), 0.0, 1.0) * u.state.x;
    float k = 1.0 + 0.06 * near;
    float2 q = ci + (p - ci) / k;
    float2 uv = (q - u.bar.xy) / u.bar.zw;
    if (abs(q.x - ci.x) < tabW * 0.5 && uv.y > 0.0 && uv.y < 1.0) {
        float a = tabT.sample(sm, uv, level(0.0)).a;
        if (a > 0.001) {
            float dark = u.panelP.w;
            float3 ink = dk(hx(0x111114u), float3(1.0, 1.0, 1.0), dark);
            float3 col = mix(ink, u.accent.rgb, smoothstep(0.15, 0.85, near));
            float alpha = a * (0.82 + 0.18 * near);
            return float4(col, alpha);
        }
    }
    return float4(0.0);
}

// Virtual bar layer refracted through the lifted magnifier lens: the bar's glass face,
// its luminous bevel rim (which bends and splits chromatically under the lens), and tab icons.
static float4 lensSample(float2 q, constant U &u, texture2d<float> tabT, sampler sm) {
    float s = u.view.w;
    float px = u.view.z;
    float dark = u.panelP.w;
    float dBar = sdRR(q, u.panel.xy, u.panel.zw, u.panelP.x);
    if (dBar >= 1.0) return float4(0.0);

    float barMask = aa(dBar, px);
    float4 layer = float4(0.0);

    float3 barFace = dk(float3(0.98, 0.985, 1.0), float3(0.24, 0.25, 0.29), dark);
    layer = overPremul(layer, barFace, (dk(0.20, 0.16, dark)) * barMask);

    float rimBar = smoothstep(-2.4 * s, -0.35 * s, dBar) * barMask;
    float innerRimBar = smoothstep(-6.0 * s, -1.4 * s, dBar) * (1.0 - smoothstep(-2.4 * s, -0.35 * s, dBar)) * barMask;
    float rimStrength = (dk(0.72, 0.48, dark)) * rimBar + (dk(0.20, 0.14, dark)) * innerRimBar;
    layer = overPremul(layer, float3(1.0), rimStrength);

    float4 ic = sampleTabIcon(q, u, tabT, sm);
    if (ic.a > 0.001) {
        layer = overPremul(layer, ic.rgb, ic.a * barMask);
    }
    return layer;
}

fragment float4 fmain(VOut in [[stage_in]],
                      constant U &u [[buffer(0)]],
                      texture2d<float> tabT [[texture(0)]],
                      sampler sm [[sampler(0)]]) {
    float px = u.view.z;
    float s = u.view.w;
    float dark = u.panelP.w;
    float2 p = in.position.xy / px;

    // 1. Resting bar layer: resting selection pill + crisp tab icons.
    float4 base = float4(0.0);
    float dBar = sdRR(p, u.panel.xy, u.panel.zw, u.panelP.x);
    if (dBar < 1.0) {
        float barMask = aa(dBar, px);
        float rest = u.lensP.z;
        if (rest > 0.01) {
            float dp = sdRR(p, u.lens.xy, u.lens.zw, 999.0);
            float a = aa(dp, px) * rest * barMask;
            if (a > 0.001) {
                // Light and dark pills, weighted by how dark the glass currently reads.
                float lightA = a * (1.0 - dark);
                base = overPremul(base, float3(1.0), dk(0.16, 0.13, dark) * a);
                base = overPremul(base, float3(0.07, 0.08, 0.11), 0.095 * lightA);
                float innerRim = smoothstep(-1.3 * s, -0.2 * s, dp) * a * dk(0.25, 0.22, dark);
                base = overPremul(base, float3(1.0), innerRim);
            }
        }
        float4 ic = sampleTabIcon(p, u, tabT, sm);
        if (ic.a > 0.001) {
            base = overPremul(base, ic.rgb, ic.a * barMask);
        }
    }

    // 2. Lifted magnifier lens (reference lines 907-943).
    float la = min(u.lensP.x, 1.0);
    if (la > 0.01) {
        float dl = sdRR(p, u.lens.xy, u.lens.zw, 999.0);
        float dls = sdRR(p - float2(0.0, 7.0 * s), u.lens.xy, u.lens.zw, 999.0);
        float sh = 1.0 - smoothstep(-9.0 * s, 17.0 * s, dls);
        float shA = (dk(0.26, 0.36, dark)) * la * sh * sh;

        float4 shadowed = base;
        if (shA > 0.001) {
            shadowed = overPremul(base, float3(0.0, 0.0, 0.02), shA);
        }

        if (dl < 1.0) {
            float2 e = float2(0.75, 0.0);
            float2 n = float2(
                sdRR(p + e.xy, u.lens.xy, u.lens.zw, 999.0) - sdRR(p - e.xy, u.lens.xy, u.lens.zw, 999.0),
                sdRR(p + e.yx, u.lens.xy, u.lens.zw, 999.0) - sdRR(p - e.yx, u.lens.xy, u.lens.zw, 999.0));
            float nl = length(n);
            n = nl > 1e-4 ? n / nl : float2(0.0, -1.0);

            // Reference cubic bevel refraction + RGB chromatic dispersion (0.76 / 1.0 / 1.24).
            float bev = u.lens.w * 0.80;
            float x = 1.0 - clamp(-dl / bev, 0.0, 1.0);
            float f = x * x * x;
            float K = u.lens.w * 0.80 * la;
            float2 q0 = u.lens.xy + (p - u.lens.xy) / u.lensP.y;

            float4 sR = lensSample(q0 - n * f * K * 0.76, u, tabT, sm);
            float4 sG = lensSample(q0 - n * f * K,        u, tabT, sm);
            float4 sB = lensSample(q0 - n * f * K * 1.24, u, tabT, sm);

            float3 bgProxy = dk(float3(0.93, 0.94, 0.97), float3(0.14, 0.15, 0.18), dark);
            float3 refractedRGB = float3(
                sR.r + bgProxy.r * (1.0 - sR.a),
                sG.g + bgProxy.g * (1.0 - sG.a),
                sB.b + bgProxy.b * (1.0 - sB.a)
            );
            float contentA = max(sR.a, max(sG.a, sB.a));

            float4 lensOut = float4(0.0);
            if (contentA > 0.001) {
                lensOut = overPremul(lensOut, refractedRGB, contentA);
            }

            // Glass body tint (reference line 930).
            lensOut = overPremul(lensOut, float3(1.0), dk(0.10, 0.07, dark));

            // Top bevel light pooling (reference line 931).
            float topPool = (dk(0.24, 0.18, dark)) * x * x * clamp(-n.y, 0.0, 1.0);
            lensOut = overPremul(lensOut, float3(1.0), topPool);

            // Bottom caustic darkening (reference line 932).
            float botCaustic = (dk(0.18, 0.24, dark)) * x * x * x * clamp(n.y, 0.0, 1.0);
            lensOut = overPremul(lensOut, float3(0.0, 0.0, 0.02), botCaustic);

            // Primary outer specular rim (reference lines 933-935).
            float rim = smoothstep(-1.9 * s, -0.35 * s, dl);
            float spec = pow(abs(dot(n, normalize(float2(-0.55, -0.83)))), 2.0);
            float rimA = rim * (dk((0.26 + 0.74 * spec), (0.22 + 0.68 * spec), dark));
            lensOut = overPremul(lensOut, float3(1.0), rimA);

            // Secondary inner rim (reference lines 936-937).
            float rim2 = smoothstep(-6.0 * s, -1.6 * s, dl) * (1.0 - rim);
            float rim2A = rim2 * (dk(0.18, 0.14, dark)) * spec;
            lensOut = overPremul(lensOut, float3(1.0), rim2A);

            float4 blended = mix(base, lensOut, la);
            base = mix(shadowed, blended, aa(dl, px));
        } else {
            base = shadowed;
        }
    }

    return clamp(base, 0.0, 1.0);
}
"""#

// MARK: - Metal Renderer

@MainActor
final class LiquidGlassTabBarRenderer: NSObject, MTKViewDelegate {
    private struct TextureKey: Equatable {
        let icons: [String]
        let barSize: CGSize
        let innerInset: CGFloat
        let cellWidth: CGFloat
        let iconSize: CGFloat
        let libraryIconSize: CGFloat
        let scale: CGFloat
    }

    let engine: LiquidGlassTabBarEngine
    let device: MTLDevice?
    private weak var view: MTKView?
    private static let maximumPendingFrames = 2
    private var pendingFrames = 0
    private var lastSubmitTime: CFTimeInterval = 0
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var sampler: MTLSamplerState?
    private var tabTex: MTLTexture?
    private var builtKey: TextureKey?

    private var icons: [String] = []
    private var barSize: CGSize = .zero
    private var innerInset: CGFloat = 4
    private var cellWidth: CGFloat = 48
    private var iconSize: CGFloat = 20
    private var libraryIconSize: CGFloat = 23
    private var isDark = false
    /// What the shader draws: 0 light, 1 dark. Eases to `isDark` so the icons
    /// cross over with the glass instead of snapping. Nil until configured.
    private var darkness: Double?
    private var lastDarknessTime: CFTimeInterval?
    private static let darknessDuration: Double = 0.25

    init(engine: LiquidGlassTabBarEngine) {
        self.engine = engine
        self.device = MTLCreateSystemDefaultDevice()
        super.init()
        setupMetal()
        engine.onWake = { [weak self] in
            self?.wake()
        }
        #if os(iOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        #endif
    }

    deinit {
        #if os(iOS)
        NotificationCenter.default.removeObserver(self)
        #endif
    }

    func attach(view: MTKView) {
        self.view = view
    }

    func updateConfig(
        icons: [String],
        barSize: CGSize,
        innerInset: CGFloat,
        cellWidth: CGFloat,
        iconSize: CGFloat,
        libraryIconSize: CGFloat,
        isDark: Bool
    ) {
        let changed = self.icons != icons
            || self.barSize != barSize
            || self.innerInset != innerInset
            || self.cellWidth != cellWidth
            || self.iconSize != iconSize
            || self.libraryIconSize != libraryIconSize
            || self.isDark != isDark
        self.icons = icons
        self.barSize = barSize
        self.innerInset = innerInset
        self.cellWidth = cellWidth
        self.iconSize = iconSize
        self.libraryIconSize = libraryIconSize
        self.isDark = isDark
        if darkness == nil { darkness = isDark ? 1 : 0 }
        if changed {
            engine.wake()
        }
    }

    private func wake() {
        guard let view else { return }
        if view.isPaused {
            let fps = max(60, view.preferredFramesPerSecond)
            engine.prepareForResume(frameInterval: 1.0 / Double(fps))
            view.isPaused = false
        }
    }

    #if os(iOS)
    @objc private func handleDidBecomeActive() {
        engine.wake()
    }

    @objc private func handleDidEnterBackground() {
        view?.isPaused = true
    }
    #endif

    private func setupMetal() {
        guard let dev = device else { return }
        queue = dev.makeCommandQueue()
        do {
            let lib = try dev.makeLibrary(source: liquidGlassTabBarShader, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vmain")
            desc.fragmentFunction = lib.makeFunction(name: "fmain")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            pipeline = nil
        }

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.mipFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        sampler = dev.makeSamplerState(descriptor: sd)
    }

    private func makeTexture(w: CGFloat, h: CGFloat, scale: CGFloat, draw: (CGContext) -> Void) -> MTLTexture? {
        guard let dev = device, w > 1, h > 1 else { return nil }
        let pw = max(1, Int((w * scale).rounded(.up)))
        let ph = max(1, Int((h * scale).rounded(.up)))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pw,
                  height: ph,
                  bitsPerComponent: 8,
                  bytesPerRow: pw * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }

        ctx.clear(CGRect(x: 0, y: 0, width: pw, height: ph))
        ctx.translateBy(x: 0, y: CGFloat(ph))
        ctx.scaleBy(x: scale, y: -scale)
        #if os(iOS)
        UIGraphicsPushContext(ctx)
        draw(ctx)
        UIGraphicsPopContext()
        #else
        let prev = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        draw(ctx)
        NSGraphicsContext.current = prev
        #endif

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pw,
            height: ph,
            mipmapped: true
        )
        desc.usage = [.shaderRead, .renderTarget]
        guard let tex = dev.makeTexture(descriptor: desc), let data = ctx.data else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, pw, ph),
            mipmapLevel: 0,
            withBytes: data,
            bytesPerRow: ctx.bytesPerRow
        )
        if tex.mipmapLevelCount > 1,
           let cb = queue?.makeCommandBuffer(),
           let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cb.commit()
        }
        return tex
    }

    private func rebuildTabTextureIfNeeded(scale: CGFloat) {
        let key = TextureKey(
            icons: icons,
            barSize: barSize,
            innerInset: innerInset,
            cellWidth: cellWidth,
            iconSize: iconSize,
            libraryIconSize: libraryIconSize,
            scale: scale
        )
        guard key != builtKey else { return }
        builtKey = key
        let libraryCG = LibraryStackIcon.templateImage
        tabTex = makeTexture(w: barSize.width, h: barSize.height, scale: scale) { ctx in
            let cy = barSize.height * 0.5
            for (index, name) in icons.enumerated() {
                let cx = innerInset + cellWidth * (CGFloat(index) + 0.5)
                if name == NavigationSymbol.library {
                    let side = libraryIconSize
                    let rect = CGRect(x: cx - side * 0.5, y: cy - side * 0.5, width: side, height: side)
                    ctx.saveGState()
                    // Undo the top-down flip locally so CGImage renders upright.
                    ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(libraryCG, in: rect)
                    ctx.restoreGState()
                } else {
                    drawSymbol(name, cx: cx, cy: cy, pt: iconSize)
                }
            }
        }
    }

    private func drawSymbol(_ name: String, cx: CGFloat, cy: CGFloat, pt: CGFloat) {
        #if os(iOS)
        let cfg = UIImage.SymbolConfiguration(pointSize: pt, weight: .semibold)
            .applying(UIImage.SymbolConfiguration.preferringMonochrome())
        let image = (UIImage(systemName: "\(name).fill", withConfiguration: cfg)
            ?? UIImage(systemName: name, withConfiguration: cfg))?
            .withTintColor(.black, renderingMode: .alwaysOriginal)
        guard let image else { return }
        image.draw(at: CGPoint(x: cx - image.size.width * 0.5, y: cy - image.size.height * 0.5))
        #else
        let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .semibold)
            .applying(.preferringMonochrome())
        let base = NSImage(systemSymbolName: "\(name).fill", accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)
        guard let image = base?.withSymbolConfiguration(cfg) else { return }
        let drawSize = image.size
        let rect = CGRect(
            x: cx - drawSize.width * 0.5,
            y: cy - drawSize.height * 0.5,
            width: drawSize.width,
            height: drawSize.height
        )
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        #endif
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        engine.wake()
    }

    private func advanceDarkness(_ now: CFTimeInterval) -> Double {
        let target: Double = isDark ? 1 : 0
        let current = darkness ?? target
        // After a pause the first frame only starts the clock.
        let elapsed = lastDarknessTime.map { min(max(now - $0, 0), 0.05) } ?? 0
        lastDarknessTime = now
        let step = engine.reduceMotion ? 1 : elapsed / Self.darknessDuration
        let next = current < target ? min(target, current + step) : max(target, current - step)
        darkness = next
        return next
    }

    func draw(in view: MTKView) {
        let size = view.bounds.size
        guard size.width > 10, size.height > 10,
              barSize.width > 10, barSize.height > 10,
              let pipeline, let sampler, let queue else { return }
        // `currentDrawable` blocks the main thread until the layer has a free
        // drawable, which stalls the page change running beside this animation.
        // Skip the tick instead while earlier frames are still waiting to show.
        // The timeout covers frames that are never reported as presented.
        if pendingFrames >= Self.maximumPendingFrames,
           CACurrentMediaTime() - lastSubmitTime < 0.25 { return }

        let scale = max(1, view.drawableSize.width / size.width)
        rebuildTabTextureIfNeeded(scale: scale)
        guard let tabTex else { return }

        let now = CACurrentMediaTime()
        engine.update(now)
        let dark = advanceDarkness(now)

        let barRect = CGRect(
            x: (size.width - barSize.width) * 0.5,
            y: LiquidGlassTabBarOverlay.bleedTop,
            width: barSize.width,
            height: barSize.height
        )
        let bh = barRect.height
        let s = bh / 54.0
        let lift = max(0, min(1.15, engine.lift.x))
        let presence = clamp01(engine.presence.x)

        // Bar glass slab swells gently when the magnifier lens lifts (reference lines 1113-1115).
        let grow = CGFloat(lift) * 1.6 * s
        let panel = barRect.insetBy(dx: -grow, dy: -grow * 0.6)
        let panelRad = panel.height * 0.5

        // Lens / selection capsule deformation driven by spring velocity & lift (reference lines 1121-1129).
        let vel = engine.sel.v
        let stretch = 1 + CGFloat(min(0.5, abs(vel) * 0.055))
        let squashY = 1 - CGFloat(min(0.14, abs(vel) * 0.014))
        let lf = CGFloat(lift)
        let pw = (cellWidth - 4 * s) * (1 + 0.34 * lf) * stretch
        let ph = (bh - 11 * s) * (1 + 0.52 * lf) * squashY
        let pc0 = CGPoint(
            x: barRect.minX + innerInset + cellWidth * (CGFloat(engine.sel.x) + 0.5),
            y: barRect.midY
        )
        let lead = CGFloat(max(-1, min(1, vel * 0.02))) * 3 * s
        let lensC = CGPoint(x: pc0.x + lead, y: pc0.y - lf * 1.5 * s)

        func v4(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> SIMD4<Float> {
            SIMD4<Float>(Float(a), Float(b), Float(c), Float(d))
        }

        var uniforms: [SIMD4<Float>] = [
            v4(size.width, size.height, scale, s),
            v4(barRect.minX, barRect.minY, barRect.width, barRect.height),
            v4(panel.midX, panel.midY, panel.width * 0.5, panel.height * 0.5),
            v4(panelRad, innerInset, CGFloat(max(1, icons.count)), CGFloat(dark * dark * (3 - 2 * dark))),
            v4(lensC.x, lensC.y, pw * 0.5, ph * 0.5),
            v4(lf * CGFloat(presence), 1 + 0.30 * lf, max(0, 1 - lf) * CGFloat(presence), CGFloat(engine.sel.x)),
            v4(CGFloat(presence), 0, 0, 0),
            v4(0.925, 0.286, 0.286, 1), // Theme.accent (#EC4949)
        ]

        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cb = queue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride * uniforms.count, index: 0)
        enc.setFragmentTexture(tabTex, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        // The simulator SDK has no presented callback; leave pacing off there.
        #if !targetEnvironment(simulator)
        pendingFrames = min(pendingFrames, Self.maximumPendingFrames - 1) + 1
        lastSubmitTime = now
        drawable.addPresentedHandler { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.pendingFrames > 0 else { return }
                self.pendingFrames -= 1
            }
        }
        #endif
        cb.present(drawable)
        cb.commit()

        engine.markDrawn()
        if engine.isSettled, dark == (isDark ? 1 : 0) {
            lastDarknessTime = nil
            view.isPaused = true
        }
    }
}
