import AppKit
import CNd7Render
import Foundation
import QuartzCore

/// Frame timing and primitive counters reported by `nd7-render` for a rendered
/// frame, exposed as a plain Swift value so callers outside `Nd7TerminalSurface`
/// never need to import `CNd7Render`.
public struct SurfaceFrameStats: Equatable, Sendable {
    public var lastBuildUs: UInt64
    public var lastGpuUs: UInt64
    public var framesRendered: UInt64
    public var rectsDrawn: UInt32
    public var glyphsDrawn: UInt32
    public var atlasGlyphs: UInt32

    public init(
        lastBuildUs: UInt64 = 0,
        lastGpuUs: UInt64 = 0,
        framesRendered: UInt64 = 0,
        rectsDrawn: UInt32 = 0,
        glyphsDrawn: UInt32 = 0,
        atlasGlyphs: UInt32 = 0
    ) {
        self.lastBuildUs = lastBuildUs
        self.lastGpuUs = lastGpuUs
        self.framesRendered = framesRendered
        self.rectsDrawn = rectsDrawn
        self.glyphsDrawn = glyphsDrawn
        self.atlasGlyphs = atlasGlyphs
    }

    init(_ raw: Nd7FrameStats) {
        self.lastBuildUs = raw.last_build_us
        self.lastGpuUs = raw.last_gpu_us
        self.framesRendered = raw.frames_rendered
        self.rectsDrawn = raw.rects_drawn
        self.glyphsDrawn = raw.glyphs_drawn
        self.atlasGlyphs = raw.atlas_glyphs
    }
}

/// `CAMetalLayer` that timestamps the moment each frame reaches the screen.
///
/// `wgpu` acquires every frame's `CAMetalDrawable` via `nextDrawable()`, and
/// keeps that drawable private, so overriding the method here is the only way
/// to register a presented handler on the frame `nd7-render` is about to
/// present. Outside benchmark modes `onPresented` is nil and a frame costs one
/// increment and one nil check.
private final class TimedMetalLayer: CAMetalLayer {
    /// Drawables handed out so far. The count at the end of a render
    /// identifies the frame that render presented.
    nonisolated(unsafe) private(set) var framesAcquired: UInt64 = 0

    /// Called with `(frame id, presentedTime)` once a frame is on screen.
    /// `presentedTime` is in the `CACurrentMediaTime` timebase and is `0` if
    /// the frame never reached the screen. Runs on a Core Animation thread.
    nonisolated(unsafe) var onPresented: (@Sendable (UInt64, CFTimeInterval) -> Void)?

    override func nextDrawable() -> CAMetalDrawable? {
        guard let drawable = super.nextDrawable() else { return nil }
        framesAcquired += 1
        if let onPresented {
            let id = framesAcquired
            drawable.addPresentedHandler { onPresented(id, $0.presentedTime) }
        }
        return drawable
    }
}

/// Shared `nd7-render` GPU context (one Metal device, queue, pipelines,
/// glyph atlas, and font cache) reused across every terminal pane created by
/// an `Nd7RenderSurfaceFactory` (Stage 6).
public final class SharedRenderContext: @unchecked Sendable {
    nonisolated(unsafe) let pointer: OpaquePointer?

    public init() {
        self.pointer = nd7_render_context_new()
    }

    public var isValid: Bool { pointer != nil }

    deinit {
        if let pointer {
            nd7_render_context_free(pointer)
        }
    }
}

/// Converts macOS AppKit scroll wheel events (precise trackpad points or
/// discrete mouse wheel notches) into whole terminal line steps without
/// amplifying decaying momentum tail events into runaway scrolling.
public struct ScrollAccumulator: Sendable {
    private var remainder: Double = 0

    public init() {}

    public mutating func reset() {
        remainder = 0
    }

    /// Consumes one scroll event's vertical delta and returns the signed whole
    /// line count to send to `nd7_surface_scroll` (positive = down/newer,
    /// negative = up/scrollback).
    public mutating func consume(
        deltaY: Double,
        hasPreciseDeltas: Bool,
        cellHeightPoints: Double,
        phase: NSEvent.Phase = [],
        momentumPhase: NSEvent.Phase = []
    ) -> Int32 {
        if phase.contains(.began) || phase.contains(.mayBegin) || phase.contains(.cancelled) {
            remainder = 0
        }
        guard deltaY.isFinite, deltaY != 0 else {
            if phase.contains(.ended) || momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled) {
                remainder = 0
            }
            return 0
        }

        // Direction reversal clears stale remainder immediately so reversing
        // scroll feels instant and never drags in the old direction.
        if remainder != 0, (remainder > 0) != (deltaY > 0) {
            remainder = 0
        }

        let scrolled: Int32
        if hasPreciseDeltas {
            let lineStep = max(12.0, cellHeightPoints.isFinite ? cellHeightPoints : 16.0)
            remainder += deltaY
            let whole = Int32((-remainder / lineStep).rounded(.towardZero))
            if whole != 0 {
                remainder += Double(whole) * lineStep
            }
            scrolled = whole
        } else {
            remainder += deltaY
            let whole = Int32((-remainder).rounded(.towardZero))
            if whole != 0 {
                remainder += Double(whole)
                scrolled = whole
            } else if phase.isEmpty && momentumPhase.isEmpty {
                // Single physical notched wheel click with fractional delta
                // still moves one line in its direction.
                remainder = 0
                scrolled = deltaY > 0 ? -1 : 1
            } else {
                scrolled = 0
            }
        }

        if momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled) {
            remainder = 0
        }
        return scrolled
    }
}

/// Frame-rate-independent edge auto-scroll controller for local drag selection.
///
/// Activates when a local left-button drag enters the top or bottom edge band
/// (within `edgeInsetPoints` of the view border, strictly inside the terminal's
/// 8 pt padding) or extends outside the pane, ramping smoothly from a gentle
/// edge velocity up to `maxLinesPerSecond` as the pointer pulls further away.
public struct SelectionAutoScroll: Sendable {
    public static let edgeInsetPoints: Double = 4.0
    public static let baseLinesPerSecond: Double = 4.0
    public static let linearSlope: Double = 0.35
    public static let quadraticSlope: Double = 0.0025
    public static let maxLinesPerSecond: Double = 120.0
    public static let maxStepSeconds: Double = 0.1

    /// Active scroll direction (`-1` = up/scrollback, `+1` = down/newer, `0` = inactive).
    public private(set) var direction: Int32 = 0
    /// Distance in points past the inner edge threshold (`>= 0`).
    public private(set) var overshootPoints: Double = 0
    private var lineAccumulator: Double = 0

    public init() {}

    public var isActive: Bool { direction != 0 }

    public mutating func reset() {
        direction = 0
        overshootPoints = 0
        lineAccumulator = 0
    }

    /// Updates auto-scroll direction and overshoot from an AppKit unflipped
    /// local Y coordinate (`0` = bottom edge, `boundsHeight` = top edge).
    /// Returns `true` while auto-scroll is active.
    @discardableResult
    public mutating func update(localY: Double, boundsHeight: Double) -> Bool {
        guard localY.isFinite, boundsHeight.isFinite, boundsHeight > Self.edgeInsetPoints * 2 else {
            reset()
            return false
        }

        let topThreshold = boundsHeight - Self.edgeInsetPoints
        let bottomThreshold = Self.edgeInsetPoints
        let newDirection: Int32
        let overshoot: Double
        if localY > topThreshold {
            newDirection = -1
            overshoot = localY - topThreshold
        } else if localY < bottomThreshold {
            newDirection = 1
            overshoot = bottomThreshold - localY
        } else {
            reset()
            return false
        }

        if newDirection != direction {
            direction = newDirection
            // Seed half a line on zone entry / reversal so the first step feels
            // crisp without jumping on a fleeting brush across the border.
            lineAccumulator = 0.5
        }
        overshootPoints = overshoot
        return true
    }

    /// Current auto-scroll velocity in lines per second (`>= 0`).
    public func linesPerSecond() -> Double {
        guard direction != 0 else { return 0 }
        let d = max(0, overshootPoints)
        let raw = Self.baseLinesPerSecond
            + Self.linearSlope * d
            + Self.quadraticSlope * d * d
        return min(Self.maxLinesPerSecond, raw)
    }

    /// Advances the fractional line accumulator by `dt` seconds and returns the
    /// signed whole line step (`< 0` = up/scrollback, `> 0` = down/newer).
    public mutating func advance(dt: Double) -> Int32 {
        guard direction != 0, dt.isFinite, dt > 0 else { return 0 }
        let clampedDt = min(dt, Self.maxStepSeconds)
        lineAccumulator += linesPerSecond() * clampedDt
        let whole = Int32(lineAccumulator.rounded(.towardZero))
        guard whole > 0 else { return 0 }
        lineAccumulator -= Double(whole)
        return direction * whole
    }
}

/// Weak proxy breaking the `CADisplayLink` <-> `Nd7RenderSurface` retain cycle.
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var target: Nd7RenderSurface?

    init(target: Nd7RenderSurface) {
        self.target = target
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let target else {
            link.invalidate()
            return
        }
        target.renderLinkFired()
    }
}

/// A terminal drawn by `nd7-render` into a `CAMetalLayer`.
///
/// The view owns the native surface and nothing else: output arrives through
/// `feed(_:)` and whatever the terminal writes back, such as a cursor position
/// report, leaves through the delegate. The process behind the terminal belongs
/// to the backend.
public final class Nd7RenderSurface: NSView, TerminalSurface {
    public weak var delegate: (any TerminalSurfaceDelegate)?

    public var view: NSView { self }

    /// Invoked after each rendered frame with the chunk that triggered it, the
    /// frame stats, and the drawable frame id. Used by the benchmark modes.
    public var onFramePresented: ((Data, SurfaceFrameStats, UInt64) -> Void)?

    /// Invoked on a Core Animation thread when a presented drawable reaches the
    /// screen; see `TimedMetalLayer.onPresented`.
    public var onFrameOnScreen: (@Sendable (UInt64, CFTimeInterval) -> Void)? {
        get { metalLayer.onPresented }
        set { metalLayer.onPresented = newValue }
    }

    /// Current terminal grid dimensions in cells.
    public var gridSize: (columns: Int, rows: Int) {
        (Int(grid.cols), Int(grid.rows))
    }

    private let metalLayer = TimedMetalLayer()

    /// The chunk last fed when `onFramePresented` is active.
    private var lastFedChunk = Data()

    /// The native surface. Every use but `deinit` runs on the main actor with
    /// the rest of the view, and `deinit` runs when nothing else holds the view.
    nonisolated(unsafe) var surface: OpaquePointer?

    /// The grid the native surface last reported, so the delegate hears about
    /// a resize only when the cell counts really change.
    private var grid = Nd7CellSize(cols: 0, rows: 0, cell_width_px: 0, cell_height_px: 0)
    /// Whether `grid` has been published to a non-nil delegate at least once.
    private var hasPublishedGrid = false

    /// Output has been fed but not drawn, so the next display-link tick owes
    /// a frame.
    private var needsRender = false

    /// When the last render began, the point the pacing gate measures from.
    private var lastRenderStart: UInt64 = 0

    /// Paces renders while output is arriving. See `scheduleRender()`.
    nonisolated(unsafe) private var renderLink: CADisplayLink?

    /// One refresh of the view's display in nanoseconds: the shortest gap
    /// between two renders.
    private var refreshIntervalNs: UInt64 = 8_333_333

    /// Timestamp (`DispatchTime.now().uptimeNanoseconds`) of the most recent
    /// user-originated input (keystroke, paste, editing shortcut, or mouse
    /// report). Used to keep the immediate synchronous render fast path active
    /// for interactive echo while pacing unsolicited background PTY bursts
    /// through `CADisplayLink`.
    private var lastUserInputTime: UInt64 = 0

    /// Window after user input during which non-erase PTY output may render
    /// synchronously for zero-latency keystroke echo.
    private static let interactiveEchoWindowNs: UInt64 = 50_000_000

    /// Maximum coalescing hold when a PTY chunk ends with an uncompleted
    /// erase/reposition sequence (e.g. `\r\x1b[2K` before a progress-bar redraw).
    private static let transientEraseHoldNs: UInt64 = 2_000_000

    /// Deadline (`uptimeNanoseconds`) until which a transient erase-only chunk
    /// holds rendering so a back-to-back redraw chunk can coalesce into the same
    /// frame. `0` when no hold is active.
    private var transientEraseHoldUntil: UInt64 = 0

    /// Fallback timer that flushes a genuine standalone clear/erase once
    /// `transientEraseHoldNs` elapses with no follow-up redraw chunk.
    nonisolated(unsafe) private var transientEraseFallbackWork: DispatchWorkItem?

    /// Safety timeout for DEC mode 2026 (`render_hold`) so a crashed/killed TUI
    /// that never emits `\x1b[?2026l` automatically flushes after 550 ms.
    nonisolated(unsafe) private var syncOutputFallbackWork: DispatchWorkItem?

    /// Whether DEC mode 2026 (`render_hold`) is currently asserted by the surface.
    private var isRenderHeld = false

    /// Test helper exposing whether the DEC 2026 safety fallback timer is armed.
    internal var hasPendingSyncOutputFallback: Bool { syncOutputFallbackWork != nil }

    /// The size the surface draws cells at. The composition overlay matches it.
    private var fontSize: CGFloat = 13

    /// Colors used by the marked-text composition overlay, kept in sync with
    /// the active theme.
    private var overlayForeground: NSColor = .textColor
    private var overlayBackground: NSColor = .textBackgroundColor

    /// Shared GPU/atlas/font context retained for the lifetime of this surface.
    private let sharedContext: SharedRenderContext?

    /// Whether completing a left-drag selection copies text to the clipboard.
    private var copyOnSelect = false

    /// Live Option-as-Alt mode (`0`=none, `1`=both, `2`=left, `3`=right).
    private var optionAsAlt: Int32

    /// Last reported lines above scrollback bottom so delegate notifications
    /// fire only on actual transitions.
    private var lastReportedScrollAboveBottom: Int = 0

    /// Currently hovered link while `⌘` is held.
    private var hoveredLink: (target: String, isFilePath: Bool)?

    /// Lightweight local `flagsChanged` monitor installed ONLY while
    /// `hoveredLink != nil` so releasing `⌘` clears hover state even when this
    /// split pane is not first responder (and thus never receives `flagsChanged`).
    nonisolated(unsafe) private var hoverFlagsMonitor: Any?

    internal var isHoveringLinkForTesting: Bool { hoveredLink != nil }
    internal var hasActiveHoverFlagsMonitor: Bool { hoverFlagsMonitor != nil }

    /// Suppresses the matching `mouseUp` (and `mouseDragged`) when `mouseDown`
    /// already consumed a `⌘`-click link open.
    private var suppressNextLeftMouseUp = false

    /// Latches at `mouseDown` whether the active left-button gesture started
    /// local selection (as opposed to PTY mouse tracking), so releasing `Shift`
    /// before `mouseUp` still honors `copyOnSelect`. `nil` when no `mouseDown`
    /// is in flight (e.g. standalone/synthetic `mouseUp`), falling back to the
    /// live mouse-capture + Shift state.
    private var leftMouseStartedLocalSelection: Bool?

    /// Tracks whether `rightMouseDown` actually dispatched a press to `nd7-render`
    /// (as opposed to opening a context menu), so `rightMouseUp` never leaks an
    /// orphan right-button release and cannot get stuck suppressed when
    /// `NSMenu.popUpContextMenu` consumes the release internally.
    private var rightMousePressedInTerminal = false

    /// Test seam overriding `NSMenu.popUpContextMenu` to avoid modal menu loops in unit tests.
    internal var presentContextMenu: ((NSMenu, NSEvent, NSView) -> Void)?

    /// Whether macOS line/word editing shortcuts translate to Emacs sequences.
    private var macosEditingShortcuts: Bool

    /// Live smooth cursor animation settings (bypassed when macOS Reduce Motion is active).
    private var cursorAnimation: TerminalCursorAnimation = .off
    private var cursorAnimationDurationMs: Double = 100.0
    private var cursorTrailLength: Double = 0.55
    private var cursorAnimateTyping: Bool = true

    /// Observer for macOS Accessibility "Reduce Motion" toggles.
    nonisolated(unsafe) private var accessibilityObserver: NSObjectProtocol?

    /// Whether a smooth cursor animation is currently in flight.
    public var isCursorAnimating: Bool {
        guard let surface else { return false }
        return nd7_surface_is_cursor_animating(surface)
    }

    /// Live background opacity (`0.0` = transparent .. `1.0` = opaque).
    public private(set) var backgroundOpacity: Double

    /// Live font family applied to the native surface (`nil` = default monospace).
    private var currentFontFamily: String?
    /// Last appearance VT sequence fed to the native surface so unchanged reloads
    /// skip redundant OSC/DECSCUSR parsing.
    private var lastAppliedVTSequence: Data?
    private let initialScrollbackBytes: UInt

    /// Accumulates fractional trackpad pixel deltas across scroll events so
    /// sub-pixel momentum tail ticks never turn into runaway line steps.
    private var scrollAccumulator = ScrollAccumulator()

    /// Drives frame-rate-independent edge auto-scrolling during local selection drags.
    private var selectionAutoScroll = SelectionAutoScroll()
    private var lastSelectionAutoScrollTickNs: UInt64 = 0
    private var lastDragLocalPoint: NSPoint?
    private var lastDragModifiers: UInt16 = 0

    internal var isSelectionAutoScrollingForTesting: Bool { selectionAutoScroll.isActive }

    /// When `true` (used when backed by `nd7d`, which already owns the PTY and
    /// answers VT queries on the server side), `write_pty` replies emitted
    /// during `feed(_:)` are dropped so queries like `ESC [ 6 n` (CPR) are
    /// never answered twice and leaked into the shell after a TUI exits.
    public var suppressFeedAnswerback: Bool

    /// `true` while `nd7_surface_feed` is executing synchronously on the main thread.
    private var isFeedingOutput = false

    /// The text an input method is composing, empty when none is in flight.
    private var markedText = ""

    /// Draws the composition, which the terminal knows nothing about.
    private var markedTextOverlay: NSTextField?

    /// The key `interpretKeyEvents(_:)` is working on, so the text an input
    /// method makes carries the physical key that made it.
    internal var keyInFlight: NSEvent?

    /// Whether the input system turned the key in flight into text, a marked
    /// composition or a command. It decides whether `keyDown(with:)` still has
    /// a key to send, so every key goes to the terminal exactly once.
    private var keyWasInterpreted = false

    /// The clipboard `copy(_:)` and `paste(_:)` use. A test points it at a
    /// pasteboard of its own so it leaves the user's clipboard alone.
    var pasteboard: NSPasteboard = .general

    /// Directory where raw clipboard/dragged images are materialized as PNGs.
    var pastedImageDirectory: URL = TerminalPasteResolver.defaultImageDirectory

    /// Translucent highlight border shown while dragging files/images from
    /// Finder or external apps over this terminal surface.
    private let dropHighlightLayer = CALayer()
    /// Centered pill shown over remote panes during drag-and-drop ("Upload to <host>").
    private let dropRemotePill = NSTextField(labelWithString: "")

    public init(
        frame frameRect: NSRect,
        fontFamily: String? = nil,
        fontSize: CGFloat = 13,
        optionAsAlt: Int32 = 2,
        macosEditingShortcuts: Bool = true,
        backgroundOpacity: Double = 1.0,
        scrollbackBytes: UInt = 10 * 1024 * 1024,
        suppressFeedAnswerback: Bool = false,
        sharedContext: SharedRenderContext? = nil,
        onFrameOnScreen: (@Sendable (UInt64, CFTimeInterval) -> Void)?
    ) {
        self.sharedContext = sharedContext
        self.currentFontFamily = Self.normalizeFontFamily(fontFamily)
        self.optionAsAlt = optionAsAlt
        self.macosEditingShortcuts = macosEditingShortcuts
        self.backgroundOpacity = Self.clampOpacity(backgroundOpacity)
        self.initialScrollbackBytes = scrollbackBytes
        self.suppressFeedAnswerback = suppressFeedAnswerback
        super.init(frame: frameRect)
        self.fontSize = fontSize
        metalLayer.onPresented = onFrameOnScreen
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureDropHighlight()
        registerForDraggedTypes(TerminalPasteResolver.draggedTypes)
        createSurface()
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyCursorAnimationToNativeSurface(renderImmediately: true)
            }
        }
    }

    public static func clampOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(1.0, max(0.0, value))
    }

    private static func normalizeFontFamily(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "SF Mono"
        else { return nil }
        return trimmed
    }

    public override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, onFrameOnScreen: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("Nd7RenderSurface is created in code, never from a nib")
    }

    deinit {
        renderLink?.invalidate()
        transientEraseFallbackWork?.cancel()
        syncOutputFallbackWork?.cancel()
        if let hoverFlagsMonitor {
            NSEvent.removeMonitor(hoverFlagsMonitor)
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
        if let surface {
            nd7_surface_free(surface)
        }
    }

    public func invalidate() {
        stopSelectionAutoScroll(clearDragPoint: true)
        leftMouseStartedLocalSelection = nil
        stopRenderLink()
        cancelTransientEraseHold()
        cancelSyncOutputFallback()
        clearHoverLinkIfNeeded(restoreCursor: .arrow)
        delegate = nil
        onFramePresented = nil
        onFrameOnScreen = nil
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
    }

    public override func makeBackingLayer() -> CALayer { metalLayer }

    /// Normalizes an OSC 7 payload (either a `file://host/path` URI or a raw
    /// POSIX path) into a clean local directory path.
    public static func normalizeWorkingDirectory(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
            let path = url.path
            return path.isEmpty ? nil : path
        }
        return trimmed.hasPrefix("/") ? trimmed : nil
    }

    // MARK: - Native surface

    private func createSurface() {
        let scale = currentScale()
        let widthPx = pixelCount(bounds.width, scale: scale)
        let heightPx = pixelCount(bounds.height, scale: scale)

        metalLayer.isOpaque = backgroundOpacity >= 0.999
        metalLayer.backgroundColor = NSColor.clear.cgColor
        metalLayer.pixelFormat = .bgra8Unorm_srgb
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: CGFloat(widthPx), height: CGFloat(heightPx))

        var config = Nd7SurfaceConfig(
            width_px: widthPx,
            height_px: heightPx,
            scale_factor: Float(scale),
            font_size_pt: Float(fontSize),
            font_family: nil,
            scrollback_bytes: initialScrollbackBytes,
            // Left/right Option filtering runs live per-event in `keyDown(with:)`
            // using `NX_DEVICELALTKEYMASK`/`NX_DEVICERALTKEYMASK`. Keep Meta
            // encoding enabled in `nd7term` so toggling `option_as_alt` live via
            // `config.toml` reload takes effect immediately on open panes;
            // non-Alt Option text marks `modAlt` consumed so composed symbols
            // still emit verbatim.
            option_as_alt: KeyMapping.optionAsAltBoth
        )
        var callbacks = Nd7Callbacks(
            user_data: Unmanaged.passUnretained(self).toOpaque(),
            // Called while nd7-render parses output or encodes a key, always on
            // the thread that called in, which is the main thread.
            write_pty: { userData, bytes, length in
                guard let userData, let bytes, length > 0 else { return }
                MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    if surface.suppressFeedAnswerback && surface.isFeedingOutput {
                        return
                    }
                    let data = Data(UnsafeBufferPointer(start: bytes, count: Int(length)))
                    if surface.isFeedingOutput {
                        surface.delegate?.surface(surface, didProduceInput: data)
                    } else {
                        surface.emitUserInput(data)
                    }
                }
            },
            title_changed: { userData, utf8, length in
                guard let userData, let utf8 else { return }
                MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    let title = String(
                        decoding: UnsafeBufferPointer(start: utf8, count: Int(length)),
                        as: UTF8.self
                    )
                    surface.delegate?.surface(surface, didChangeTitle: title)
                }
            },
            pwd_changed: { userData, utf8, length in
                guard let userData, let utf8, length > 0 else { return }
                MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    let raw = String(
                        decoding: UnsafeBufferPointer(start: utf8, count: Int(length)),
                        as: UTF8.self
                    )
                    if let path = Nd7RenderSurface.normalizeWorkingDirectory(raw) {
                        surface.delegate?.surface(surface, didChangeWorkingDirectory: path)
                    }
                }
            },
            bell: { userData in
                guard let userData else { return }
                MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    surface.delegate?.surfaceDidRingBell(surface)
                }
            },
            desktop_notification: { userData, titlePtr, titleLen, bodyPtr, bodyLen in
                guard let userData else { return }
                MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    let title: String
                    if let titlePtr, titleLen > 0 {
                        title = String(
                            decoding: UnsafeBufferPointer(start: titlePtr, count: Int(titleLen)),
                            as: UTF8.self
                        )
                    } else {
                        title = ""
                    }
                    let body: String
                    if let bodyPtr, bodyLen > 0 {
                        body = String(
                            decoding: UnsafeBufferPointer(start: bodyPtr, count: Int(bodyLen)),
                            as: UTF8.self
                        )
                    } else {
                        body = ""
                    }
                    guard !title.isEmpty || !body.isEmpty else { return }
                    surface.delegate?.surface(
                        surface,
                        didReceiveDesktopNotification: title,
                        body: body
                    )
                }
            },
            // The shell decides what reaches the clipboard. Answering `true`
            // tells the terminal its request was taken, which is as much as
            // the surface knows: the shell may still refuse it.
            clipboard_write: { userData, _, utf8, length in
                guard let userData, let utf8 else { return false }
                return MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    guard let delegate = surface.delegate else { return false }
                    let text = String(
                        decoding: UnsafeBufferPointer(start: utf8, count: Int(length)),
                        as: UTF8.self
                    )
                    delegate.surface(surface, didRequestClipboardWrite: text)
                    return true
                }
            },
            clipboard_read: { userData, _ in
                guard let userData else { return false }
                return MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    return surface.delegate?.surfaceDidRequestClipboardRead(surface) != nil
                }
            },
            render_hold: { userData, held in
                guard let userData else { return }
                MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    surface.handleRenderHold(held)
                }
            },
            progress_report: nil,
            resize_request: nil
        )

        let layerPointer = Unmanaged.passUnretained(metalLayer).toOpaque()
        let sharedPtr = sharedContext?.pointer
        let created: OpaquePointer?
        if let family = currentFontFamily, !family.isEmpty {
            created = family.withCString { cFamily in
                config.font_family = cFamily
                if let sharedPtr {
                    return nd7_surface_new_metal_shared(sharedPtr, layerPointer, &config, &callbacks)
                }
                return nd7_surface_new_metal(layerPointer, &config, &callbacks)
            }
        } else if let sharedPtr {
            created = nd7_surface_new_metal_shared(sharedPtr, layerPointer, &config, &callbacks)
        } else {
            created = nd7_surface_new_metal(layerPointer, &config, &callbacks)
        }
        guard let created else {
            fputs("nd7-render: no Metal surface; this pane stays blank\n", stderr)
            return
        }
        surface = created
        nd7_surface_set_background_opacity(created, Float(backgroundOpacity))
        metalLayer.isOpaque = backgroundOpacity >= 0.999
        metalLayer.backgroundColor = NSColor.clear.cgColor
        grid = nd7_surface_cell_size(created)
        _ = nd7_surface_render_force(created)
    }

    // MARK: - TerminalSurface

    public func feed(_ vtBytes: Data) {
        guard let surface, !vtBytes.isEmpty else { return }
        if onFramePresented != nil {
            lastFedChunk = vtBytes
        }
        isFeedingOutput = true
        defer { isFeedingOutput = false }
        vtBytes.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            _ = nd7_surface_feed(surface, base, UInt(vtBytes.count))
        }
        notifyScrollOffsetIfChanged()
        if Self.endsWithTransientErase(vtBytes) {
            scheduleTransientEraseHold()
        } else {
            let wasHeld = transientEraseHoldUntil != 0
            cancelTransientEraseHold()
            if wasHeld {
                needsRender = false
            }
            scheduleRender(isPtyOutput: true)
        }
    }

    public var hasActiveSelection: Bool {
        guard let surface else { return false }
        var len: UInt = 0
        guard let ptr = nd7_surface_selection_text(surface, &len) else { return false }
        nd7_bytes_free(ptr, len)
        return len > 0
    }

    public var scrollLinesAboveBottom: Int {
        guard let surface else { return 0 }
        return Int(nd7_surface_scroll_above_bottom(surface))
    }

    public func scrollToBottom() {
        guard let surface else { return }
        nd7_surface_scroll_to_bottom(surface)
        notifyScrollOffsetIfChanged()
        scheduleRender()
    }

    @discardableResult
    public func search(query: String, caseSensitive: Bool) -> (total: Int, current: Int) {
        guard let surface else { return (0, 0) }
        let status: Nd7SearchStatus = query.utf8CString.withUnsafeBufferPointer { _ in
            let bytes = Array(query.utf8)
            return bytes.withUnsafeBufferPointer { buf in
                nd7_surface_search(surface, buf.baseAddress, UInt(buf.count), caseSensitive)
            }
        }
        notifyScrollOffsetIfChanged()
        scheduleRender()
        return (Int(status.total), Int(status.current))
    }

    @discardableResult
    public func stepSearch(forward: Bool) -> (total: Int, current: Int) {
        guard let surface else { return (0, 0) }
        let status = nd7_surface_search_step(surface, forward)
        notifyScrollOffsetIfChanged()
        scheduleRender()
        return (Int(status.total), Int(status.current))
    }

    public func clearSearch() {
        guard let surface else { return }
        nd7_surface_search_clear(surface)
        scheduleRender()
    }

    private func notifyScrollOffsetIfChanged() {
        let current = scrollLinesAboveBottom
        if current != lastReportedScrollAboveBottom {
            lastReportedScrollAboveBottom = current
            delegate?.surface(self, didChangeScrollOffset: current)
        }
    }

    public func resize(pixelSize: CGSize, scale: CGFloat) {
        guard let surface else { return }
        let widthPx = UInt32(max(1, pixelSize.width.rounded()))
        let heightPx = UInt32(max(1, pixelSize.height.rounded()))

        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: CGFloat(widthPx), height: CGFloat(heightPx))

        publish(nd7_surface_resize(surface, widthPx, heightPx, Float(scale)))
        metalLayer.isOpaque = backgroundOpacity >= 0.999
        metalLayer.backgroundColor = NSColor.clear.cgColor
        renderForced()
    }

    public func setFocus(_ focused: Bool) {
        guard let surface else { return }
        if !focused {
            stopSelectionAutoScroll(clearDragPoint: true)
            clearHoverLinkIfNeeded()
            suppressNextLeftMouseUp = false
            leftMouseStartedLocalSelection = nil
            rightMousePressedInTerminal = false
            discardActiveMarkedTextIfNeeded()
        }
        nd7_surface_focus(surface, focused)
        scheduleRender()
    }

    /// Applies the active font size, terminal color palette (via xterm OSC
    /// 10/11/12/4), cursor shape (via DECSCUSR), copy-on-select, and IME
    /// overlay colors.
    public func applyAppearance(_ appearance: TerminalAppearance) {
        guard let surface else { return }
        copyOnSelect = appearance.copyOnSelect
        optionAsAlt = appearance.optionAsAlt
        macosEditingShortcuts = appearance.macosEditingShortcuts
        cursorAnimation = appearance.cursorAnimation
        cursorAnimationDurationMs = appearance.cursorAnimationDurationMs
        cursorTrailLength = appearance.cursorTrailLength
        cursorAnimateTyping = appearance.cursorAnimateTyping
        applyCursorAnimationToNativeSurface(renderImmediately: false)
        nd7_surface_set_ligatures(surface, appearance.ligatures)
        setBackgroundOpacity(appearance.backgroundOpacity, renderImmediately: false)
        overlayForeground = appearance.foreground
        overlayBackground = appearance.background
        markedTextOverlay?.backgroundColor = overlayBackground

        let nextFamily = Self.normalizeFontFamily(appearance.fontFamily)
        if nextFamily != currentFontFamily {
            currentFontFamily = nextFamily
            let updatedGrid: Nd7CellSize
            if let nextFamily {
                updatedGrid = nextFamily.withCString { cFamily in
                    nd7_surface_set_font_family(surface, cFamily)
                }
            } else {
                updatedGrid = nd7_surface_set_font_family(surface, nil)
            }
            publish(updatedGrid)
        }

        let nextFontSize = appearance.font.pointSize
        if nextFontSize != fontSize {
            fontSize = nextFontSize
            publish(nd7_surface_set_font_size(surface, Float(fontSize)))
        }

        let sequence = appearance.vtSequence()
        if sequence != lastAppliedVTSequence {
            lastAppliedVTSequence = sequence
            sequence.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                _ = nd7_surface_feed(surface, base, UInt(sequence.count))
            }
        }
        if window != nil {
            renderForced()
        } else {
            needsRender = true
        }
    }

    /// Applies the current cursor animation configuration to `nd7-render`,
    /// automatically disabling motion when macOS Reduce Motion is active.
    private func applyCursorAnimationToNativeSurface(renderImmediately: Bool) {
        guard let surface else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let style: Nd7CursorAnimStyle
        if reduceMotion {
            style = Nd7CursorAnimStyle_Off
        } else {
            switch cursorAnimation {
            case .off: style = Nd7CursorAnimStyle_Off
            case .glide: style = Nd7CursorAnimStyle_Glide
            case .smear: style = Nd7CursorAnimStyle_Smear
            case .comet: style = Nd7CursorAnimStyle_Comet
            }
        }
        var cfg = Nd7CursorAnimConfig(
            style: style,
            duration_ms: Float(cursorAnimationDurationMs),
            trail_length: Float(cursorTrailLength),
            animate_typing: cursorAnimateTyping
        )
        nd7_surface_set_cursor_animation(surface, &cfg)
        if renderImmediately {
            scheduleRender()
        }
    }

    /// Updates the premultiplied terminal background opacity live (`0.0..=1.0`),
    /// toggling `CAMetalLayer.isOpaque` so frosted behind-window blur shows
    /// smoothly through translucent backgrounds while opaque mode stays fast.
    public func setBackgroundOpacity(_ opacity: Double, renderImmediately: Bool = true) {
        let clamped = Self.clampOpacity(opacity)
        backgroundOpacity = clamped
        if let surface {
            nd7_surface_set_background_opacity(surface, Float(clamped))
        }
        metalLayer.isOpaque = clamped >= 0.999
        metalLayer.backgroundColor = NSColor.clear.cgColor
        if renderImmediately {
            if window != nil {
                renderForced()
            } else {
                needsRender = true
            }
        }
    }

    // MARK: - Keyboard input

    public override var acceptsFirstResponder: Bool { true }

    public override func resignFirstResponder() -> Bool {
        if !markedText.isEmpty {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        return super.resignFirstResponder()
    }

    /// Claims standard macOS line-editing `Cmd` shortcuts (`Cmd+Left`,
    /// `Cmd+Right`, `Cmd+Backspace`, `Cmd+ForwardDelete`) before AppKit falls
    /// through with a system beep, while leaving `Cmd+Opt+Arrows` and menu
    /// shortcuts completely untouched.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard macosEditingShortcuts,
              window?.firstResponder === self,
              markedText.isEmpty,
              event.type == .keyDown,
              let bytes = KeyMapping.macOSEditingBytes(
                  keyCode: event.keyCode, flags: event.modifierFlags
              )
        else {
            return super.performKeyEquivalent(with: event)
        }
        if scrollLinesAboveBottom > 0 {
            scrollToBottom()
        }
        emitUserInput(Data(bytes))
        return true
    }

    /// Keys the user holds Ctrl or Cmd with go straight to the encoder, which
    /// keeps Ctrl-C an interrupt. Standard macOS line/word editing shortcuts
    /// emit their expected terminal sequences directly when
    /// `macos_editing_shortcuts` is enabled, and Option-modified keys matching
    /// `option_as_alt` bypass `interpretKeyEvents` to emit real Emacs Meta
    /// sequences (`ESC <key>`) instead of macOS symbols. Everything else goes
    /// through the input system, so dead keys, Arabic layouts, and full input
    /// methods all get their turn before the terminal sees anything.
    public override func keyDown(with event: NSEvent) {
        if macosEditingShortcuts,
           markedText.isEmpty,
           let bytes = KeyMapping.macOSEditingBytes(
               keyCode: event.keyCode, flags: event.modifierFlags
           )
        {
            if scrollLinesAboveBottom > 0 {
                scrollToBottom()
            }
            emitUserInput(Data(bytes))
            return
        }

        if markedText.isEmpty,
           event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command)
        {
            send(event, text: event.characters ?? "")
            return
        }

        if markedText.isEmpty,
           KeyMapping.shouldTreatOptionAsAlt(
               flags: event.modifierFlags, optionAsAlt: optionAsAlt
           )
        {
            send(
                event,
                text: event.charactersIgnoringModifiers ?? "",
                optionAsAltActive: true
            )
            return
        }

        keyInFlight = event
        keyWasInterpreted = false
        interpretKeyEvents([event])
        keyInFlight = nil
        // Nothing came back: no input context, or an input method that neither
        // made text nor asked for a command. The key is still the user's.
        if !keyWasInterpreted {
            send(event, text: event.characters ?? "")
        }
    }

    /// Hands a key the user pressed to the encoder, carrying `text` as what it
    /// typed. The text is not always the event's own: an input method may have
    /// turned the key into something else.
    private func send(_ event: NSEvent, text: String, optionAsAltActive: Bool = false) {
        let mods = KeyMapping.modifiers(from: event.modifierFlags)
        let cleanText = (mods & KeyMapping.modCtrl) == 0
            ? KeyMapping.sanitizedText(text)
            : ""
        // With Ctrl held, pass no text: nd7term encodes the control sequence
        // itself, rather than taking the raw control character the layout made.
        // Function-key PUA sentinels (U+F700..U+F8FF) are also stripped so
        // arrows and nav keys encode properly under Kitty keyboard protocol.
        send(
            action: event.isARepeat ? Nd7KeyAction_Repeat : Nd7KeyAction_Press,
            key: KeyMapping.physicalKey(from: event.keyCode),
            mods: mods,
            text: cleanText,
            unshiftedCodepoint: KeyMapping.unshiftedCodepoint(from: event),
            optionAsAltActive: optionAsAltActive
        )
    }

    /// Hands the key to `nd7-render`, which encodes it and gives the bytes
    /// back through `write_pty`, and so to the delegate.
    private func send(
        action: Nd7KeyAction,
        key: Int32,
        mods: UInt16,
        text: String,
        unshiftedCodepoint: UInt32,
        optionAsAltActive: Bool = false
    ) {
        guard let surface else { return }

        let bytes = Array(text.utf8)
        var consumed: UInt16 = (!bytes.isEmpty && (mods & KeyMapping.modShift) != 0)
            ? KeyMapping.modShift
            : 0
        // When Option produced composed macOS text (not Option-as-Alt), mark
        // `modAlt` as consumed so `nd7term` emits the composed text verbatim.
        if !bytes.isEmpty && !optionAsAltActive && (mods & KeyMapping.modAlt) != 0 {
            consumed |= KeyMapping.modAlt
        }

        let handled = bytes.withUnsafeBufferPointer { buffer in
            var keyEvent = Nd7KeyEvent(
                action: action,
                key: key,
                mods: mods,
                consumed_mods: consumed,
                // nd7term encodes nothing for a key marked as composing, which
                // is what a key the input method handed back mid-composition
                // should do: the composed text comes later, through insertText.
                composing: !markedText.isEmpty,
                utf8: buffer.baseAddress,
                utf8_len: UInt(buffer.count),
                unshifted_codepoint: unshiftedCodepoint
            )
            return nd7_surface_key(surface, &keyEvent)
        }
        if handled, scrollLinesAboveBottom != lastReportedScrollAboveBottom {
            notifyScrollOffsetIfChanged()
            scheduleRender()
        }
    }

    // MARK: - Mouse input

    public override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        if leftMouseStartedLocalSelection == true {
            lastDragModifiers = KeyMapping.modifiers(from: event.modifierFlags)
        }
        if event.modifierFlags.contains(.command), let window {
            let locInWin = window.mouseLocationOutsideOfEventStream
            updateHoverLink(windowPoint: locInWin, commandHeld: true)
        } else {
            clearHoverLinkIfNeeded()
        }
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearHoverLinkIfNeeded(restoreCursor: .arrow)
    }

    public override func mouseDown(with event: NSEvent) {
        discardActiveMarkedTextIfNeeded()
        stopSelectionAutoScroll(clearDragPoint: true)
        suppressNextLeftMouseUp = false
        leftMouseStartedLocalSelection = nil
        // The pane has no other way to learn it was clicked: the surface sits
        // over the whole pane, so the click stops here.
        delegate?.surfaceDidReceiveClick(self)
        if event.modifierFlags.contains(.command) {
            updateHoverLink(windowPoint: event.locationInWindow, commandHeld: true)
            if let hit = hoveredLink {
                suppressNextLeftMouseUp = true
                clearHoverLinkIfNeeded()
                delegate?.surface(self, didRequestOpenLink: hit.target, isFilePath: hit.isFilePath)
                return
            }
        }
        let capturesMouse = surface.map { nd7_surface_captures_mouse($0) } ?? false
        let localSelection = !capturesMouse || event.modifierFlags.contains(.shift)
        leftMouseStartedLocalSelection = localSelection
        if localSelection {
            lastDragLocalPoint = convert(event.locationInWindow, from: nil)
            lastDragModifiers = KeyMapping.modifiers(from: event.modifierFlags)
        }
        sendMouse(event, action: Nd7MouseAction_Press, button: Nd7MouseButton_Left)
    }

    public override func mouseDragged(with event: NSEvent) {
        clearHoverLinkIfNeeded()
        guard !suppressNextLeftMouseUp else { return }
        sendMouse(event, action: Nd7MouseAction_Motion, button: Nd7MouseButton_Left)
        if leftMouseStartedLocalSelection == true {
            let local = convert(event.locationInWindow, from: nil)
            let mods = KeyMapping.modifiers(from: event.modifierFlags)
            updateSelectionAutoScroll(localPoint: local, modifiers: mods)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        stopSelectionAutoScroll(clearDragPoint: true)
        if suppressNextLeftMouseUp {
            suppressNextLeftMouseUp = false
            leftMouseStartedLocalSelection = nil
            return
        }
        let startedLocalSelection = leftMouseStartedLocalSelection
        leftMouseStartedLocalSelection = nil
        sendMouse(event, action: Nd7MouseAction_Release, button: Nd7MouseButton_Left)
        let capturesMouse = surface.map { nd7_surface_captures_mouse($0) } ?? false
        let shouldCopy = startedLocalSelection ?? (!capturesMouse || event.modifierFlags.contains(.shift))
        if copyOnSelect, shouldCopy {
            copy(nil)
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            updateHoverLink(windowPoint: event.locationInWindow, commandHeld: true)
        } else {
            clearHoverLinkIfNeeded()
        }
        sendMouse(event, action: Nd7MouseAction_Motion, button: Nd7MouseButton_None)
    }

    public override func rightMouseDown(with event: NSEvent) {
        discardActiveMarkedTextIfNeeded()
        stopSelectionAutoScroll(clearDragPoint: true)
        delegate?.surfaceDidReceiveClick(self)
        rightMousePressedInTerminal = false
        let capturesMouse = surface.map { nd7_surface_captures_mouse($0) } ?? false
        if !capturesMouse || event.modifierFlags.contains(.shift) {
            let link = detectLink(windowPoint: event.locationInWindow)
            let localPoint = convert(event.locationInWindow, from: nil)
            if let menu = delegate?.surface(
                self,
                contextMenuAt: localPoint,
                linkTarget: link?.target,
                isFilePath: link?.isFilePath ?? false
            ) {
                if let presentContextMenu {
                    presentContextMenu(menu, event, self)
                } else {
                    NSMenu.popUpContextMenu(menu, with: event, for: self)
                }
                return
            }
        }
        rightMousePressedInTerminal = true
        sendMouse(event, action: Nd7MouseAction_Press, button: Nd7MouseButton_Right)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        clearHoverLinkIfNeeded()
        guard rightMousePressedInTerminal else { return }
        sendMouse(event, action: Nd7MouseAction_Motion, button: Nd7MouseButton_Right)
    }

    public override func rightMouseUp(with event: NSEvent) {
        guard rightMousePressedInTerminal else { return }
        rightMousePressedInTerminal = false
        sendMouse(event, action: Nd7MouseAction_Release, button: Nd7MouseButton_Right)
    }

    public override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        discardActiveMarkedTextIfNeeded()
        delegate?.surfaceDidReceiveClick(self)
        sendMouse(event, action: Nd7MouseAction_Press, button: Nd7MouseButton_Middle)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDragged(with: event)
            return
        }
        clearHoverLinkIfNeeded()
        sendMouse(event, action: Nd7MouseAction_Motion, button: Nd7MouseButton_Middle)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseUp(with: event)
            return
        }
        sendMouse(event, action: Nd7MouseAction_Release, button: Nd7MouseButton_Middle)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        let scale = max(1.0, Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0))
        let cellHeightPt = grid.cell_height_px > 0
            ? Double(grid.cell_height_px) / scale
            : max(12.0, Double(fontSize) * 1.25)
        let scrolled = scrollAccumulator.consume(
            deltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            cellHeightPoints: cellHeightPt,
            phase: event.phase,
            momentumPhase: event.momentumPhase
        )
        guard scrolled != 0 else { return }
        discardActiveMarkedTextIfNeeded()
        clearHoverLinkIfNeeded()

        let point: (x: Float, y: Float)
        if leftMouseStartedLocalSelection == true,
           event.window == nil,
           let lastLocal = lastDragLocalPoint
        {
            point = pixelPoint(fromLocal: lastLocal)
        } else {
            point = pixelPoint(of: event)
        }
        let mods = KeyMapping.modifiers(from: event.modifierFlags)
        if nd7_surface_scroll(surface, scrolled, mods, point.x, point.y) {
            notifyScrollOffsetIfChanged()
            scheduleRender()
        }
    }

    private func detectLink(
        windowPoint: NSPoint
    ) -> (target: String, isFilePath: Bool, vpRow: UInt16, startCol: UInt16, endCol: UInt16)? {
        guard let surface else { return nil }
        let local = convert(windowPoint, from: nil)
        guard bounds.contains(local) else { return nil }
        let scale = currentScale()
        let xPx = Float(local.x * scale)
        let yPx = Float((bounds.height - local.y) * scale)
        let hit = nd7_surface_link_at_point(surface, xPx, yPx)
        guard hit.kind != 0, let ptr = hit.utf8 else { return nil }
        let target = String(
            decoding: UnsafeBufferPointer(start: ptr, count: Int(hit.utf8_len)),
            as: UTF8.self
        )
        nd7_bytes_free(ptr, hit.utf8_len)
        return (target, hit.kind == 2, hit.vp_row, hit.start_col, hit.end_col)
    }

    internal func handleObservedFlagsChanged(_ event: NSEvent) {
        if !event.modifierFlags.contains(.command) {
            clearHoverLinkIfNeeded()
        }
    }

    private func updateHoverLink(windowPoint: NSPoint, commandHeld: Bool) {
        guard commandHeld, let surface, let hit = detectLink(windowPoint: windowPoint) else {
            clearHoverLinkIfNeeded()
            return
        }
        hoveredLink = (hit.target, hit.isFilePath)
        if hoverFlagsMonitor == nil {
            hoverFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleObservedFlagsChanged(event)
                }
                return event
            }
        }
        if nd7_surface_set_hover_link(surface, true, hit.vpRow, hit.startCol, hit.endCol) {
            scheduleRender()
        }
        NSCursor.pointingHand.set()
    }

    private func clearHoverLinkIfNeeded(restoreCursor: NSCursor = .iBeam) {
        if let monitor = hoverFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            hoverFlagsMonitor = nil
        }
        let hadHover = hoveredLink != nil
        hoveredLink = nil
        if let surface, nd7_surface_set_hover_link(surface, false, 0, 0, 0) {
            scheduleRender()
        }
        if hadHover {
            restoreCursor.set()
        }
    }

    /// Follows the pointer even when no button is down, so a program that
    /// asked for motion reporting hears about it.
    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            )
        )
    }

    /// Hands the pointer event to `nd7-render`, which reports it to whatever
    /// runs in the terminal, or moves the selection itself when nothing asked
    /// for mouse reporting.
    private func sendMouse(_ event: NSEvent, action: Nd7MouseAction, button: Nd7MouseButton) {
        guard let surface else { return }
        let point = pixelPoint(of: event)
        var mouseEvent = Nd7MouseEvent(
            action: action,
            button: button,
            mods: KeyMapping.modifiers(from: event.modifierFlags),
            x_px: point.x,
            y_px: point.y
        )
        if nd7_surface_mouse(surface, &mouseEvent) {
            scheduleRender()
        }
    }

    /// Where the pointer is in the surface's pixels, counted from the top-left
    /// corner. AppKit counts y up from the bottom of the view.
    private func pixelPoint(of event: NSEvent) -> (x: Float, y: Float) {
        pixelPoint(fromLocal: convert(event.locationInWindow, from: nil))
    }

    private func pixelPoint(fromLocal local: NSPoint) -> (x: Float, y: Float) {
        let scale = currentScale()
        return (Float(local.x * scale), Float((bounds.height - local.y) * scale))
    }

    private func stopSelectionAutoScroll(clearDragPoint: Bool = false) {
        selectionAutoScroll.reset()
        lastSelectionAutoScrollTickNs = 0
        if clearDragPoint {
            lastDragLocalPoint = nil
            lastDragModifiers = 0
        }
    }

    private func updateSelectionAutoScroll(localPoint: NSPoint, modifiers: UInt16) {
        lastDragLocalPoint = localPoint
        lastDragModifiers = modifiers
        let wasActive = selectionAutoScroll.isActive
        let active = selectionAutoScroll.update(
            localY: Double(localPoint.y),
            boundsHeight: Double(bounds.height)
        )
        if active {
            if !wasActive {
                lastSelectionAutoScrollTickNs = DispatchTime.now().uptimeNanoseconds
            }
            startRenderLinkIfNeeded()
        } else {
            stopSelectionAutoScroll()
        }
    }

    @discardableResult
    private func applySelectionAutoScrollStep(dt: Double) -> Int32 {
        guard selectionAutoScroll.isActive, let surface, let local = lastDragLocalPoint else {
            return 0
        }
        let lines = selectionAutoScroll.advance(dt: dt)
        guard lines != 0 else { return 0 }
        let px = pixelPoint(fromLocal: local)
        if nd7_surface_scroll(surface, lines, lastDragModifiers, px.x, px.y) {
            cancelTransientEraseHold()
            notifyScrollOffsetIfChanged()
            needsRender = true
            return lines
        }
        return 0
    }

    private func advanceSelectionAutoScrollIfNeeded() -> Bool {
        guard selectionAutoScroll.isActive else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        let dt = lastSelectionAutoScrollTickNs == 0
            ? 0.0
            : Double(now &- lastSelectionAutoScrollTickNs) / 1_000_000_000.0
        lastSelectionAutoScrollTickNs = now
        _ = applySelectionAutoScrollStep(dt: dt)
        return selectionAutoScroll.isActive
    }

    @discardableResult
    internal func stepSelectionAutoScrollForTesting(dt: Double) -> Int32 {
        applySelectionAutoScrollStep(dt: dt)
    }

    // MARK: - Clipboard

    /// Puts the selected text on the clipboard. Text a program asks to copy
    /// takes the other road, through the delegate.
    @objc public func copy(_ sender: Any?) {
        guard let surface else { return }
        var length: UInt = 0
        guard let bytes = nd7_surface_selection_text(surface, &length), length > 0 else { return }
        let text = String(
            decoding: UnsafeBufferPointer(start: bytes, count: Int(length)),
            as: UTF8.self
        )
        nd7_bytes_free(bytes, length)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Sends the clipboard's content to the terminal, bracketed when the
    /// program running in it asked for that. Supports Finder file copies
    /// (shell-escaped paths), plain text, and raw clipboard images (saved to
    /// `/tmp/aim-paste/` locally, or streamed to remote Aim Roam hosts).
    @objc public func paste(_ sender: Any?) {
        if delegate?.surfaceRemoteHostLabel(self) != nil {
            guard let payload = TerminalPasteResolver.resolvePastePayload(
                from: pasteboard,
                imageDirectory: pastedImageDirectory,
                preferImageOverText: false
            ) else { return }
            switch payload {
            case let .text(text):
                pasteResolvedText(text)
            case let .files(items):
                discardActiveMarkedTextIfNeeded()
                if delegate?.surface(self, didRequestFileTransfer: items) == true {
                    return
                }
                // Fallback if delegate declined remote transfer: reuse already-staged
                // items without re-reading the pasteboard or leaking ephemeral copies.
                if let text = TerminalPasteResolver.formatStagedItems(
                    items,
                    imageDirectory: pastedImageDirectory
                ) {
                    pasteResolvedText(text)
                }
            }
            return
        }

        guard let text = TerminalPasteResolver.resolvePasteText(
            from: pasteboard,
            imageDirectory: pastedImageDirectory
        ) else { return }
        pasteResolvedText(text)
    }

    private func pasteResolvedText(_ text: String) {
        discardActiveMarkedTextIfNeeded()
        guard let surface, !text.isEmpty else { return }
        let handled = Array(text.utf8).withUnsafeBufferPointer { buffer in
            nd7_surface_paste(surface, buffer.baseAddress, UInt(buffer.count))
        }
        if handled, scrollLinesAboveBottom != lastReportedScrollAboveBottom {
            notifyScrollOffsetIfChanged()
            scheduleRender()
        }
    }

    // MARK: - Drag and drop (Finder files, images, text)

    private func configureDropHighlight() {
        dropHighlightLayer.cornerRadius = 8
        dropHighlightLayer.borderWidth = 2
        dropHighlightLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        dropHighlightLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
        dropHighlightLayer.isHidden = true
        dropHighlightLayer.zPosition = 100
        metalLayer.addSublayer(dropHighlightLayer)

        dropRemotePill.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        dropRemotePill.textColor = .white
        dropRemotePill.alignment = .center
        dropRemotePill.drawsBackground = false
        dropRemotePill.wantsLayer = true
        dropRemotePill.layer?.cornerRadius = 12
        dropRemotePill.layer?.backgroundColor = NSColor.systemCyan.withAlphaComponent(0.88).cgColor
        dropRemotePill.isHidden = true
    }

    private func layoutDropRemotePill() {
        guard !dropRemotePill.isHidden else { return }
        let textSize = dropRemotePill.intrinsicContentSize
        let width = min(bounds.width - 24, textSize.width + 24)
        let height = textSize.height + 10
        dropRemotePill.frame = NSRect(
            x: ((bounds.width - width) * 0.5).rounded(),
            y: ((bounds.height - height) * 0.5).rounded(),
            width: max(0, width),
            height: height
        )
    }

    private func setDropHighlighted(_ highlighted: Bool, pasteboard: NSPasteboard? = nil) {
        let remoteHost = highlighted ? delegate?.surfaceRemoteHostLabel(self) : nil
        let fileCount = pasteboard.map(TerminalPasteResolver.fileDropCount(from:)) ?? 0
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        let showRemoteUpload = highlighted && remoteHost != nil && fileCount > 0 && !optionHeld

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropHighlightLayer.frame = bounds.insetBy(dx: 2, dy: 2)
        if showRemoteUpload {
            dropHighlightLayer.borderColor = NSColor.systemCyan.withAlphaComponent(0.90).cgColor
            dropHighlightLayer.backgroundColor = NSColor.systemCyan.withAlphaComponent(0.12).cgColor
        } else {
            dropHighlightLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
            dropHighlightLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
        }
        dropHighlightLayer.isHidden = !highlighted
        CATransaction.commit()

        if showRemoteUpload, let host = remoteHost {
            if dropRemotePill.superview == nil {
                addSubview(dropRemotePill)
            }
            dropRemotePill.stringValue = fileCount > 1
                ? "Upload \(fileCount) files to \(host)"
                : "Upload to \(host)"
            dropRemotePill.isHidden = false
            layoutDropRemotePill()
        } else {
            dropRemotePill.isHidden = true
            dropRemotePill.removeFromSuperview()
        }
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard TerminalPasteResolver.canAcceptDrop(from: sender.draggingPasteboard) else {
            return []
        }
        setDropHighlighted(true, pasteboard: sender.draggingPasteboard)
        return .copy
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard TerminalPasteResolver.canAcceptDrop(from: sender.draggingPasteboard) else {
            setDropHighlighted(false)
            return []
        }
        setDropHighlighted(true, pasteboard: sender.draggingPasteboard)
        return .copy
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setDropHighlighted(false)
    }

    public override func draggingEnded(_ sender: any NSDraggingInfo) {
        setDropHighlighted(false)
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setDropHighlighted(false)
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        if !optionHeld, delegate?.surfaceRemoteHostLabel(self) != nil {
            guard let payload = TerminalPasteResolver.resolvePastePayload(
                from: sender.draggingPasteboard,
                imageDirectory: pastedImageDirectory,
                preferImageOverText: true
            ) else { return false }
            delegate?.surfaceDidReceiveClick(self)
            switch payload {
            case let .text(text):
                pasteResolvedText(text)
                return true
            case let .files(items):
                discardActiveMarkedTextIfNeeded()
                if delegate?.surface(self, didRequestFileTransfer: items) == true {
                    return true
                }
                if let text = TerminalPasteResolver.formatStagedItems(
                    items,
                    imageDirectory: pastedImageDirectory
                ) {
                    pasteResolvedText(text)
                    return true
                }
                return false
            }
        }

        guard let text = TerminalPasteResolver.resolvePasteText(
            from: sender.draggingPasteboard,
            imageDirectory: pastedImageDirectory,
            preferImageOverText: true
        ) else { return false }
        delegate?.surfaceDidReceiveClick(self)
        pasteResolvedText(text)
        return true
    }

    public override func selectAll(_ sender: Any?) {
        guard let surface else { return }
        nd7_surface_select_all(surface)
        scheduleRender()
    }

    // MARK: - AppKit geometry

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !dropHighlightLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dropHighlightLayer.frame = bounds.insetBy(dx: 2, dy: 2)
            CATransaction.commit()
            layoutDropRemotePill()
        }
        resizeToBounds()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateRefreshInterval()
        resizeToBounds()
    }

    /// The display link belongs to the window the view has left. Stop it on
    /// detach; a later chunk of output makes a new one for whichever window
    /// the view joins.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRefreshInterval()
        stopRenderLink()
        cancelTransientEraseHold()
        cancelSyncOutputFallback()
        clearHoverLinkIfNeeded(restoreCursor: window == nil ? .arrow : .iBeam)
        if window == nil {
            stopSelectionAutoScroll(clearDragPoint: true)
            suppressNextLeftMouseUp = false
            leftMouseStartedLocalSelection = nil
            rightMousePressedInTerminal = false
            discardActiveMarkedTextIfNeeded()
        }
        guard window != nil else { return }
        if isRenderHeld {
            armSyncOutputFallbackIfNeeded()
        }
        if bounds.width >= 1, bounds.height >= 1 {
            // Re-attaching a previously hidden window's CAMetalLayer can leave
            // its drawable stale if bounds did not change; render a fresh frame
            // immediately so window-switch crossfades never show a torn/blank pane.
            needsRender = false
            renderForced()
        } else if needsRender {
            needsRender = false
            renderFrame()
        }
    }

    private func resizeToBounds() {
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        let scale = currentScale()
        resize(
            pixelSize: CGSize(width: bounds.width * scale, height: bounds.height * scale),
            scale: scale
        )
    }

    private func currentScale() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func pixelCount(_ points: CGFloat, scale: CGFloat) -> UInt32 {
        UInt32(max(1, (points * scale).rounded()))
    }

    public var cellPixelSize: (width: UInt16, height: UInt16)? {
        guard grid.cell_width_px > 0, grid.cell_height_px > 0 else { return nil }
        return (UInt16(clamping: grid.cell_width_px), UInt16(clamping: grid.cell_height_px))
    }

    private func publish(_ newGrid: Nd7CellSize) {
        let changed = newGrid.cols != grid.cols
            || newGrid.rows != grid.rows
            || newGrid.cell_width_px != grid.cell_width_px
            || newGrid.cell_height_px != grid.cell_height_px
        grid = newGrid
        guard let delegate, changed || !hasPublishedGrid else { return }
        hasPublishedGrid = true
        delegate.surface(self, didResizeGridToColumns: Int(newGrid.cols), rows: Int(newGrid.rows))
    }

    // MARK: - Rendering

    /// Records the timestamp of user-originated input and forwards it to the
    /// delegate so its immediate echo can render without waiting for vsync.
    private func emitUserInput(_ data: Data) {
        lastUserInputTime = DispatchTime.now().uptimeNanoseconds
        delegate?.surface(self, didProduceInput: data)
    }

    /// O(1) tail inspection detecting PTY chunks that end on a line/screen erase,
    /// carriage return, cursor reposition, or cursor hide with no visible redraw
    /// text after it (e.g. progress bars emitting `\r\x1b[2K` or `\r` + spaces
    /// in a separate `write()` before drawing the updated line).
    public static func endsWithTransientErase(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var end = bytes.count
            guard end > 0 else { return false }

            var matched = false
            // Bound iterations to prevent pathological trailer scanning.
            var steps = 0
            while end > 0 && steps < 16 {
                steps += 1
                let last = bytes[end - 1]

                // 1. Trailing carriage return (`\r`).
                if last == 0x0D {
                    end -= 1
                    matched = true
                    continue
                }

                // 2. Trailing ASCII spaces preceded directly by `\r` (non-ANSI
                //    space-overwrite clear used by `schollz/progressbar` et al.).
                if last == 0x20 {
                    var idx = end
                    let minIdx = max(0, end - 512)
                    while idx > minIdx && bytes[idx - 1] == 0x20 {
                        idx -= 1
                    }
                    if idx < end && idx > 0 && bytes[idx - 1] == 0x0D {
                        end = idx - 1
                        matched = true
                        continue
                    }
                    break
                }

                // 3. Trailing DECTCEM cursor hide (`ESC [ ? 2 5 l`).
                if last == 0x6C /* 'l' */ && end >= 6
                    && bytes[end - 6] == 0x1B
                    && bytes[end - 5] == 0x5B /* '[' */
                    && bytes[end - 4] == 0x3F /* '?' */
                    && bytes[end - 3] == 0x32 /* '2' */
                    && bytes[end - 2] == 0x35 /* '5' */
                {
                    end -= 6
                    matched = true
                    continue
                }

                // 4. Trailing CSI erase/reposition (`EL` K, `ED` J, `CUP` H,
                //    `HVP` f, `CHA` G) with optional parameter bytes `0x30..0x3F`.
                if last == 0x4B /* 'K' */
                    || last == 0x4A /* 'J' */
                    || last == 0x48 /* 'H' */
                    || last == 0x66 /* 'f' */
                    || last == 0x47 /* 'G' */
                {
                    var idx = end - 1
                    let minIdx = max(0, idx - 16)
                    while idx > minIdx && bytes[idx - 1] >= 0x30 && bytes[idx - 1] <= 0x3F {
                        idx -= 1
                    }
                    if idx >= 2 && bytes[idx - 1] == 0x5B /* '[' */ && bytes[idx - 2] == 0x1B {
                        end = idx - 2
                        matched = true
                        continue
                    }
                }

                break
            }

            return matched
        }
    }

    private func cancelSyncOutputFallback() {
        syncOutputFallbackWork?.cancel()
        syncOutputFallbackWork = nil
    }

    private func armSyncOutputFallbackIfNeeded() {
        guard syncOutputFallbackWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncOutputFallbackWork = nil
                if self.window != nil {
                    self.renderForced()
                } else {
                    self.needsRender = true
                }
            }
        }
        syncOutputFallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(550), execute: work)
    }

    private func handleRenderHold(_ held: Bool) {
        isRenderHeld = held
        if !held {
            cancelSyncOutputFallback()
            return
        }
        armSyncOutputFallbackIfNeeded()
    }

    private func cancelTransientEraseHold() {
        transientEraseHoldUntil = 0
        transientEraseFallbackWork?.cancel()
        transientEraseFallbackWork = nil
    }

    /// Holds rendering for at most `transientEraseHoldNs` (2 ms) when a chunk
    /// ends on an erase/reposition sequence so a follow-up redraw chunk arrives
    /// before the blank row or transient column-0 cursor is ever presented.
    private func scheduleTransientEraseHold() {
        guard window != nil else {
            if onFramePresented != nil {
                renderFrame()
            } else {
                needsRender = true
            }
            return
        }

        needsRender = true
        let now = DispatchTime.now().uptimeNanoseconds
        // Only arm a fresh deadline when not already holding so a continuous
        // stream of erases cannot starve rendering past 2 ms.
        if transientEraseHoldUntil == 0 {
            transientEraseHoldUntil = now &+ Self.transientEraseHoldNs
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.transientEraseFallbackWork = nil
                    self.transientEraseHoldUntil = 0
                    guard self.needsRender, self.window != nil else { return }
                    let sinceLastRender = DispatchTime.now().uptimeNanoseconds &- self.lastRenderStart
                    if sinceLastRender >= self.refreshIntervalNs {
                        self.needsRender = false
                        self.renderFrame()
                    } else {
                        self.startRenderLinkIfNeeded()
                    }
                }
            }
            transientEraseFallbackWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + .nanoseconds(Int(Self.transientEraseHoldNs)),
                execute: work
            )
        }
        startRenderLinkIfNeeded()
    }

    /// Decides when the bytes just fed reach the screen.
    ///
    /// A render blocks until the compositor hands back a drawable, which can
    /// take a whole refresh, so rendering every chunk of output pins the main
    /// thread to the refresh rate and leaves the rest of the output queueing
    /// behind it. Render on the spot only for direct UI actions or recent
    /// interactive keystroke echo when nothing is already waiting and a refresh
    /// has passed since the last render began. Unsolicited background PTY
    /// output is always paced by the display link, at most once per refresh.
    private func scheduleRender(isPtyOutput: Bool = false) {
        // Off screen there is no refresh to pace against, and a display link
        // needs the view in a window. Only render synchronously when a headless
        // benchmark/test hook (`onFramePresented`) is attached; otherwise defer
        // until the view enters a window so background panes never burn GPU time.
        guard window != nil else {
            if onFramePresented != nil {
                renderFrame()
            } else {
                needsRender = true
            }
            return
        }

        let now = DispatchTime.now().uptimeNanoseconds
        let sinceLastRender = now &- lastRenderStart
        let allowImmediate = !isPtyOutput || (
            lastUserInputTime != 0 && (now &- lastUserInputTime) <= Self.interactiveEchoWindowNs
        )
        if allowImmediate, sinceLastRender >= refreshIntervalNs {
            needsRender = false
            renderFrame()
            return
        }

        needsRender = true
        startRenderLinkIfNeeded()
    }

    private func startRenderLinkIfNeeded() {
        guard window != nil, renderLink == nil else { return }
        let proxy = DisplayLinkProxy(target: self)
        let link = displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        renderLink = link
    }

    private func stopRenderLink() {
        renderLink?.invalidate()
        renderLink = nil
    }

    /// A tick with nothing to draw, no in-flight cursor animation, and no active
    /// selection auto-scroll ends the burst so idle panes do not wake up on vsync.
    fileprivate func renderLinkFired() {
        let autoScrolling = advanceSelectionAutoScrollIfNeeded()
        if transientEraseHoldUntil != 0 {
            if DispatchTime.now().uptimeNanoseconds < transientEraseHoldUntil {
                return
            }
            cancelTransientEraseHold()
        }
        let animating = surface.map { nd7_surface_is_cursor_animating($0) } ?? false
        if needsRender || animating {
            needsRender = false
            renderFrame()
        } else if !autoScrolling {
            stopRenderLink()
        }
    }

    private func renderFrame() {
        guard let surface else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        let rendered = nd7_surface_render(surface)
        if rendered {
            lastRenderStart = start
            if let onFramePresented {
                onFramePresented(
                    lastFedChunk,
                    SurfaceFrameStats(nd7_surface_stats(surface)),
                    metalLayer.framesAcquired
                )
            }
        }
        if nd7_surface_is_cursor_animating(surface) {
            startRenderLinkIfNeeded()
        }
    }

    private func updateRefreshInterval() {
        let hz = window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond
            ?? 60
        refreshIntervalNs = UInt64(1_000_000_000 / max(1, hz))
    }

    // MARK: - Benchmark support

    /// The `nd7-render` version string reported by the native library.
    public static func rendererVersion() -> String {
        String(cString: nd7_render_version())
    }

    /// Injects a synthetic key press directly into `nd7_surface_key`, routing
    /// the encoded VT bytes through the delegate just like a real keystroke.
    public func injectKeyPress(key: Int32, ascii: UInt8) {
        guard let surface else { return }
        var byte = ascii
        withUnsafePointer(to: &byte) { ptr in
            var event = Nd7KeyEvent(
                action: Nd7KeyAction_Press,
                key: key,
                mods: 0,
                consumed_mods: 0,
                composing: false,
                utf8: ptr,
                utf8_len: 1,
                unshifted_codepoint: UInt32(ascii)
            )
            _ = nd7_surface_key(surface, &event)
        }
    }

    /// Feeds raw VT bytes directly into the terminal without scheduling a
    /// render, for measuring bulk scrollback ingest separately from present.
    public func injectOutput(_ bytes: [UInt8]) {
        guard let surface, !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            _ = nd7_surface_feed(surface, base, UInt(buffer.count))
        }
    }

    /// Forces a render even when the terminal reports clean.
    public func renderForced() {
        guard let surface else { return }
        needsRender = false
        let start = DispatchTime.now().uptimeNanoseconds
        if nd7_surface_render_force(surface) {
            lastRenderStart = start
        }
        if window != nil, nd7_surface_is_cursor_animating(surface) {
            startRenderLinkIfNeeded()
        }
    }
}

// MARK: - Text input

/// Dead keys, an Arabic or other non-Latin layout, and full input methods all
/// reach the terminal through here: AppKit interprets the key and reports the
/// text it made, or the command it stands for.
///
/// The protocol predates Swift's concurrency annotations, hence
/// `@preconcurrency`: AppKit calls it on the main thread, where the view lives.
extension Nd7RenderSurface: @preconcurrency NSTextInputClient {
    /// Text an input method settled on. It arrives with the key that triggered
    /// it still in flight, so the terminal learns which key was pressed as well
    /// as what it typed.
    public func insertText(_ string: Any, replacementRange: NSRange) {
        keyWasInterpreted = true
        let wasMarked = !markedText.isEmpty
        let text = Self.plainText(string)
        unmarkText()
        guard !text.isEmpty else { return }

        if !wasMarked, let event = keyInFlight {
            send(event, text: text)
        } else {
            // Committed IME composition (including Ctrl+M/J/K/L commits) or
            // text with no key behind it (Character Viewer, dictation): emit
            // pure text without the trigger key/modifiers so Ctrl-based IME
            // commits do not drop the composed string for a raw control byte.
            send(
                action: Nd7KeyAction_Press,
                key: 0,
                mods: 0,
                text: text,
                unshiftedCodepoint: 0
            )
        }
    }

    /// How AppKit reports Return, Tab, Escape, Backspace and the arrows. The
    /// key itself goes to the encoder, which knows what each one means to a
    /// terminal; the selector does not. Passing empty text prevents macOS
    /// function-key PUA characters (`U+F700..U+F8FF`) from bypassing Kitty
    /// keyboard protocol encoding.
    public override func doCommand(by selector: Selector) {
        keyWasInterpreted = true
        guard let event = keyInFlight else { return }
        send(event, text: "")
    }

    public func setMarkedText(
        _ string: Any,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        keyWasInterpreted = true
        markedText = Self.plainText(string)
        showComposition()
    }

    private func discardActiveMarkedTextIfNeeded() {
        guard !markedText.isEmpty else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    public func unmarkText() {
        markedText = ""
        showComposition()
    }

    public func hasMarkedText() -> Bool { !markedText.isEmpty }

    public func markedRange() -> NSRange {
        markedText.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: markedText.utf16.count)
    }

    /// The caret sits after the composition. A terminal has no text an input
    /// method could select outside one.
    public func selectedRange() -> NSRange {
        markedText.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: markedText.utf16.count, length: 0)
    }

    /// The composition is drawn here, not styled by the input method.
    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// The screen holds cells, not text an input method can read back.
    public func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        nil
    }

    public func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Where an input method puts its candidate window, in screen coordinates.
    public func firstRect(
        forCharacterRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSRect {
        let anchor = compositionAnchor()
        guard let window else { return anchor }
        return window.convertToScreen(convert(anchor, to: nil))
    }

    /// The cell a composition is shown on: the one the last frame drew the
    /// cursor in. The overlay and the input method's candidate window both
    /// read this rectangle, so they stay together.
    ///
    /// The renderer measures in physical pixels down from the top-left corner
    /// of the drawable; the view measures in points up from its bottom-left,
    /// as a view that does not flip its coordinates does.
    ///
    /// A cursor scrolled out of the viewport has no cell, and the pane's
    /// bottom-left one stands in. A cursor the program has hidden keeps its
    /// place: a full-screen program hides it and still composes where it is.
    private func compositionAnchor() -> NSRect {
        guard let surface else { return .zero }
        let scale = currentScale()
        let cursor = nd7_surface_cursor_rect(surface)
        guard cursor.in_viewport else {
            let cell = nd7_surface_cell_size(surface)
            return NSRect(
                x: 0,
                y: 0,
                width: CGFloat(cell.cell_width_px) / scale,
                height: CGFloat(cell.cell_height_px) / scale
            )
        }

        let height = CGFloat(cursor.height_px) / scale
        return NSRect(
            x: CGFloat(cursor.x_px) / scale,
            y: bounds.height - CGFloat(cursor.y_px) / scale - height,
            width: CGFloat(cursor.width_px) / scale,
            height: height
        )
    }

    /// Shows the composition over the terminal, underlined as macOS draws
    /// marked text, and takes it away when the composition ends.
    private func showComposition() {
        guard !markedText.isEmpty else {
            markedTextOverlay?.removeFromSuperview()
            markedTextOverlay = nil
            return
        }

        let overlay = markedTextOverlay ?? makeMarkedTextOverlay()
        overlay.attributedStringValue = NSAttributedString(
            string: markedText,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
                .foregroundColor: overlayForeground,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]
        )
        overlay.backgroundColor = overlayBackground
        overlay.sizeToFit()
        overlay.setFrameOrigin(compositionAnchor().origin)
    }

    private func makeMarkedTextOverlay() -> NSTextField {
        let overlay = NSTextField(labelWithString: "")
        overlay.drawsBackground = true
        overlay.backgroundColor = overlayBackground
        addSubview(overlay)
        markedTextOverlay = overlay
        return overlay
    }

    /// The text in what an input method hands over, which is a string or an
    /// attributed one.
    private static func plainText(_ string: Any) -> String {
        if let attributed = string as? NSAttributedString { return attributed.string }
        return string as? String ?? ""
    }
}

/// Makes the `nd7-render` surfaces the shell puts in its panes.
public final class Nd7RenderSurfaceFactory: TerminalSurfaceFactory {
    /// Shared GPU device, queue, pipelines, glyph atlas, and font cache reused
    /// across every terminal surface created by this factory.
    public let sharedContext = SharedRenderContext()

    public var fontFamily: String?
    public var fontSize: CGFloat
    public var optionAsAlt: Int32
    public var macosEditingShortcuts: Bool
    public var backgroundOpacity: Double
    public var scrollbackBytes: UInt
    public var suppressFeedAnswerback: Bool

    public init(
        fontFamily: String? = nil,
        fontSize: CGFloat = 13,
        optionAsAlt: Int32 = 2,
        macosEditingShortcuts: Bool = true,
        backgroundOpacity: Double = 1.0,
        scrollbackBytes: UInt = 10 * 1024 * 1024,
        suppressFeedAnswerback: Bool = false
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.optionAsAlt = optionAsAlt
        self.macosEditingShortcuts = macosEditingShortcuts
        self.backgroundOpacity = Nd7RenderSurface.clampOpacity(backgroundOpacity)
        self.scrollbackBytes = scrollbackBytes
        self.suppressFeedAnswerback = suppressFeedAnswerback
    }

    /// The surface only draws, so neither the block nor its directory reaches
    /// it: the backend runs the block's process and feeds the output in.
    public func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
        Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 800, height: 480),
            fontFamily: fontFamily,
            fontSize: fontSize,
            optionAsAlt: optionAsAlt,
            macosEditingShortcuts: macosEditingShortcuts,
            backgroundOpacity: backgroundOpacity,
            scrollbackBytes: scrollbackBytes,
            suppressFeedAnswerback: suppressFeedAnswerback,
            sharedContext: sharedContext,
            onFrameOnScreen: nil
        )
    }
}
