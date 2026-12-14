import AppKit
import CNd7Render
import Foundation
import QuartzCore

/// `CAMetalLayer` that timestamps the moment each frame reaches the screen.
///
/// `wgpu` acquires every frame's `CAMetalDrawable` by sending `nextDrawable` to the
/// layer it was handed, and it keeps that drawable private, so overriding the method
/// here is the only way to register a presented handler on the frame `nd7-render` is
/// about to present. Outside the benchmark modes `onPresented` is nil and a frame
/// costs one increment and one nil check.
final class TimedMetalLayer: CAMetalLayer {
    /// Drawables handed out so far. The count at the end of a render identifies the
    /// frame that render presented.
    private(set) var framesAcquired: UInt64 = 0

    /// Called with `(frame id, presentedTime)` once a frame is on screen. `presentedTime`
    /// is in the `CACurrentMediaTime` timebase and is `0` if the frame never reached the
    /// screen. Runs on a Core Animation thread, not the main thread.
    var onPresented: ((UInt64, CFTimeInterval) -> Void)?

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

/// Native AppKit `NSView` backed by a `CAMetalLayer` driven by `nd7-render`.
final class TerminalView: NSView {
    private var metalLayer: TimedMetalLayer!
    private var surface: OpaquePointer?
    private let pty = PtyProcess()
    private var fontSizePt: Float = 13.0
    private var lastGrid = Nd7CellSize(cols: 80, rows: 24, cell_width_px: 0, cell_height_px: 0)
    private var ptyStarted = false
    /// Output has been fed but not yet drawn, so the next display-link tick owes a frame.
    private var needsRender = false
    /// `DispatchTime` at which the last render began, the reference for the pacing gate.
    private var lastRenderStart: UInt64 = 0
    /// Paces renders during a burst; alive only while output is arriving. See `scheduleRender`.
    private var renderLink: CADisplayLink?
    /// One refresh of the view's display, in nanoseconds: the shortest gap between renders.
    private var refreshIntervalNs: UInt64 = 8_333_333

    /// Optional command override (defaults to login shell `/bin/zsh -l`).
    var shellExecutable: String = "/bin/zsh"
    var shellArguments: [String] = ["-l"]

    /// Policy toggle for OSC 52 clipboard writes (reads are always denied).
    var allowOsc52Write: Bool = true

    /// Hook invoked after each rendered frame with the chunk that triggered it, the frame
    /// statistics, and the id of the frame just presented (used by the benchmark modes).
    var onFramePresented: ((Data, Nd7FrameStats, UInt64) -> Void)?
    var onProcessExit: ((Int32) -> Void)?

    /// Hook invoked when a frame reaches the screen; see `TimedMetalLayer.onPresented`.
    var onFrameOnScreen: ((UInt64, CFTimeInterval) -> Void)? {
        get { metalLayer?.onPresented }
        set {
            if metalLayer == nil {
                _ = layer
            }
            metalLayer.onPresented = newValue
        }
    }

    private var lastFedChunk = Data()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        pty.stop()
        if let s = surface {
            nd7_surface_free(s)
            surface = nil
        }
    }

    private func commonInit() {
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    override func makeBackingLayer() -> CALayer {
        let layer = TimedMetalLayer()
        layer.isOpaque = true
        layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer.pixelFormat = .bgra8Unorm_srgb
        self.metalLayer = layer
        return layer
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        updateRefreshInterval()
        if surface == nil {
            initializeSurface()
        }
        if !ptyStarted {
            startPty()
        }
        window?.makeFirstResponder(self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateRefreshInterval()
        syncSizeAndRender()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncSizeAndRender()
    }

    override func layout() {
        super.layout()
        syncSizeAndRender()
    }

    // MARK: - Surface & PTY lifecycle

    private func currentScaleFactor() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func initializeSurface() {
        if metalLayer == nil {
            _ = layer
        }
        guard let metalLayer else { return }

        let scale = currentScaleFactor()
        let widthPx = max(1, UInt32((bounds.width * scale).rounded()))
        let heightPx = max(1, UInt32((bounds.height * scale).rounded()))

        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: CGFloat(widthPx), height: CGFloat(heightPx))

        var cfg = Nd7SurfaceConfig(
            width_px: widthPx,
            height_px: heightPx,
            scale_factor: Float(scale),
            font_size_pt: fontSizePt,
            font_family: nil,
            scrollback_bytes: 10 * 1024 * 1024,
            option_as_alt: 0
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var cb = Nd7Callbacks(
            user_data: selfPtr,
            write_pty: { userData, data, len in
                guard let userData, let data, len > 0 else { return }
                let view = Unmanaged<TerminalView>.fromOpaque(userData).takeUnretainedValue()
                let buf = UnsafeBufferPointer(start: data, count: Int(len))
                view.pty.write(buf)
            },
            title_changed: { userData, utf8, len in
                guard let userData, let utf8 else { return }
                let view = Unmanaged<TerminalView>.fromOpaque(userData).takeUnretainedValue()
                let title = String(
                    decoding: UnsafeBufferPointer(start: utf8, count: Int(len)),
                    as: UTF8.self
                )
                view.window?.title = title.isEmpty ? "nd7" : title
            },
            pwd_changed: nil,
            bell: { _ in
                NSSound.beep()
            },
            desktop_notification: nil,
            clipboard_write: { userData, _, utf8, len in
                guard let userData, let utf8 else { return false }
                let view = Unmanaged<TerminalView>.fromOpaque(userData).takeUnretainedValue()
                guard view.allowOsc52Write else { return false }
                let text = String(
                    decoding: UnsafeBufferPointer(start: utf8, count: Int(len)),
                    as: UTF8.self
                )
                let pb = NSPasteboard.general
                pb.clearContents()
                return pb.setString(text, forType: .string)
            },
            clipboard_read: { _, _ in
                // OSC 52 clipboard reads are denied by default (security policy).
                return false
            },
            render_hold: nil,
            progress_report: nil,
            resize_request: nil
        )

        let layerPtr = Unmanaged.passUnretained(metalLayer).toOpaque()
        guard let created = nd7_surface_new_metal(layerPtr, &cfg, &cb) else {
            fputs("nd7-terminal: failed to initialize Metal surface\n", stderr)
            return
        }
        self.surface = created
        self.lastGrid = nd7_surface_cell_size(created)
        _ = nd7_surface_render_force(created)
    }

    private func startPty() {
        ptyStarted = true
        pty.onOutput = { [weak self] data in
            DispatchQueue.main.async {
                self?.consumePtyData(data)
            }
        }
        pty.onExit = { [weak self] code in
            DispatchQueue.main.async {
                self?.onProcessExit?(code)
            }
        }

        let scale = currentScaleFactor()
        let pxW = UInt16(min(UInt32(UInt16.max), UInt32((bounds.width * scale).rounded())))
        let pxH = UInt16(min(UInt32(UInt16.max), UInt32((bounds.height * scale).rounded())))
        do {
            try pty.start(
                executable: shellExecutable,
                arguments: shellArguments,
                cols: max(1, lastGrid.cols),
                rows: max(1, lastGrid.rows),
                pixelWidth: pxW,
                pixelHeight: pxH
            )
        } catch {
            let msg = "Failed to spawn \(shellExecutable): \(error)\r\n"
            if let s = surface {
                msg.utf8.withContiguousStorageIfAvailable { buf in
                    _ = nd7_surface_feed(s, buf.baseAddress, UInt(buf.count))
                }
                _ = nd7_surface_render_force(s)
            }
        }
    }

    private func consumePtyData(_ data: Data) {
        guard let surface else { return }
        lastFedChunk = data
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            _ = nd7_surface_feed(surface, ptr, UInt(data.count))
        }
        scheduleRender()
    }

    /// Decide when the bytes just fed reach the screen.
    ///
    /// A render blocks in `nextDrawable` until the compositor hands back a drawable, which
    /// can take a whole refresh, so rendering every chunk pins the main thread to the
    /// refresh rate and leaves PTY output queueing behind it. Render on the spot only when
    /// a refresh has passed since the last render began and nothing is already waiting —
    /// the idle case, where a drawable is free and keystroke echo must not wait. Otherwise
    /// the display link renders it, at most one frame per tick.
    private func scheduleRender() {
        if !needsRender, DispatchTime.now().uptimeNanoseconds &- lastRenderStart >= refreshIntervalNs {
            renderFrame()
            return
        }
        needsRender = true
        if renderLink == nil {
            let link = displayLink(target: self, selector: #selector(renderLinkFired))
            link.add(to: .main, forMode: .common)
            renderLink = link
        }
    }

    /// A tick with nothing to draw ends the burst: the link holds a strong reference to
    /// this view, so it exists only while output is arriving.
    @objc private func renderLinkFired() {
        guard needsRender else {
            renderLink?.invalidate()
            renderLink = nil
            return
        }
        needsRender = false
        renderFrame()
    }

    private func renderFrame() {
        guard let surface else { return }
        lastRenderStart = DispatchTime.now().uptimeNanoseconds
        guard nd7_surface_render(surface) else { return }
        onFramePresented?(lastFedChunk, nd7_surface_stats(surface), metalLayer.framesAcquired)
    }

    private func updateRefreshInterval() {
        let hz = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        refreshIntervalNs = UInt64(1_000_000_000 / max(1, hz))
    }

    private func syncSizeAndRender() {
        guard let surface, let metalLayer else { return }
        let scale = currentScaleFactor()
        let widthPx = max(1, UInt32((bounds.width * scale).rounded()))
        let heightPx = max(1, UInt32((bounds.height * scale).rounded()))
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: CGFloat(widthPx), height: CGFloat(heightPx))

        let grid = nd7_surface_resize(surface, widthPx, heightPx, Float(scale))
        if grid.cols != lastGrid.cols || grid.rows != lastGrid.rows {
            lastGrid = grid
            pty.resize(
                cols: grid.cols,
                rows: grid.rows,
                pixelWidth: UInt16(min(widthPx, UInt32(UInt16.max))),
                pixelHeight: UInt16(min(heightPx, UInt32(UInt16.max)))
            )
        }
        _ = nd7_surface_render_force(surface)
    }

    // MARK: - Focus

    func setFocused(_ focused: Bool) {
        guard let surface else { return }
        nd7_surface_focus(surface, focused)
        _ = nd7_surface_render(surface)
    }

    // MARK: - Keyboard input

    override func keyDown(with event: NSEvent) {
        guard let surface else { return }
        let mods = KeyMapping.modifiers(from: event.modifierFlags)
        let physKey = KeyMapping.physicalKey(from: event.keyCode)
        let action: Nd7KeyAction = event.isARepeat ? Nd7KeyAction_Repeat : Nd7KeyAction_Press
        let unshifted = KeyMapping.unshiftedCodepoint(from: event)

        // When Ctrl is held, let nd7term encode control sequences cleanly without raw control UTF-8.
        let hasCtrl = (mods & KeyMapping.modCtrl) != 0
        let text = hasCtrl ? "" : (event.characters ?? "")
        let utf8Bytes = Array(text.utf8)

        let consumed: UInt16 = (!utf8Bytes.isEmpty && (mods & KeyMapping.modShift) != 0)
            ? KeyMapping.modShift
            : 0

        utf8Bytes.withUnsafeBufferPointer { buf in
            var keyEvent = Nd7KeyEvent(
                action: action,
                key: physKey,
                mods: mods,
                consumed_mods: consumed,
                composing: false,
                utf8: buf.baseAddress,
                utf8_len: UInt(buf.count),
                unshifted_codepoint: unshifted
            )
            _ = nd7_surface_key(surface, &keyEvent)
        }
    }

    /// Programmatically inject a single ASCII key press through the exact same C ABI key path
    /// (used by `--bench-latency`).
    func injectKeyPress(key: Int32, ascii: UInt8) {
        guard let surface else { return }
        var b = ascii
        withUnsafePointer(to: &b) { ptr in
            var ev = Nd7KeyEvent(
                action: Nd7KeyAction_Press,
                key: key,
                mods: 0,
                consumed_mods: 0,
                composing: false,
                utf8: ptr,
                utf8_len: 1,
                unshifted_codepoint: UInt32(ascii)
            )
            _ = nd7_surface_key(surface, &ev)
        }
    }

    /// Feed terminal output straight into the surface, bypassing the PTY
    /// (used by `--bench-startup` to fill scrollback deterministically).
    func injectOutput(_ bytes: [UInt8]) {
        guard let surface else { return }
        bytes.withUnsafeBufferPointer { buf in
            _ = nd7_surface_feed(surface, buf.baseAddress, UInt(buf.count))
        }
    }

    /// Render and present one frame unconditionally (used by `--bench-startup`).
    func renderForced() {
        guard let surface else { return }
        _ = nd7_surface_render_force(surface)
    }

    func currentStats() -> Nd7FrameStats {
        guard let surface else { return Nd7FrameStats() }
        return nd7_surface_stats(surface)
    }

    // MARK: - Mouse & scroll input

    private func surfacePixelPoint(from event: NSEvent) -> (Float, Float) {
        let local = convert(event.locationInWindow, from: nil)
        let scale = currentScaleFactor()
        let x = Float(local.x * scale)
        let y = Float((bounds.height - local.y) * scale)
        return (x, y)
    }

    private func sendMouse(action: Nd7MouseAction, button: Nd7MouseButton, event: NSEvent) {
        guard let surface else { return }
        let (x, y) = surfacePixelPoint(from: event)
        var ev = Nd7MouseEvent(
            action: action,
            button: button,
            mods: KeyMapping.modifiers(from: event.modifierFlags),
            x_px: x,
            y_px: y
        )
        if nd7_surface_mouse(surface, &ev) {
            _ = nd7_surface_render(surface)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(action: Nd7MouseAction_Press, button: Nd7MouseButton_Left, event: event)
    }

    override func mouseDragged(with event: NSEvent) {
        sendMouse(action: Nd7MouseAction_Motion, button: Nd7MouseButton_Left, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        sendMouse(action: Nd7MouseAction_Release, button: Nd7MouseButton_Left, event: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        sendMouse(action: Nd7MouseAction_Press, button: Nd7MouseButton_Right, event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        sendMouse(action: Nd7MouseAction_Release, button: Nd7MouseButton_Right, event: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        sendMouse(action: Nd7MouseAction_Press, button: Nd7MouseButton_Middle, event: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        sendMouse(action: Nd7MouseAction_Release, button: Nd7MouseButton_Middle, event: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 10.0 : event.scrollingDeltaY
        let lines = Int32((-dy).rounded(.towardZero))
        let delta = lines == 0 ? (dy > 0 ? Int32(-1) : (dy < 0 ? Int32(1) : Int32(0))) : lines
        guard delta != 0 else { return }
        let (x, y) = surfacePixelPoint(from: event)
        let mods = KeyMapping.modifiers(from: event.modifierFlags)
        if nd7_surface_scroll(surface, delta, mods, x, y) {
            _ = nd7_surface_render(surface)
        }
    }

    // MARK: - Edit & Zoom actions

    @objc func copy(_ sender: Any?) {
        guard let surface else { return }
        var len: UInt = 0
        guard let ptr = nd7_surface_selection_text(surface, &len), len > 0 else { return }
        let text = String(
            decoding: UnsafeBufferPointer(start: ptr, count: Int(len)),
            as: UTF8.self
        )
        nd7_bytes_free(ptr, len)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard let surface, let text = NSPasteboard.general.string(forType: .string) else { return }
        let bytes = Array(text.utf8)
        bytes.withUnsafeBufferPointer { buf in
            _ = nd7_surface_paste(surface, buf.baseAddress, UInt(buf.count))
        }
    }

    override func selectAll(_ sender: Any?) {
        guard let surface else { return }
        nd7_surface_select_all(surface)
        _ = nd7_surface_render(surface)
    }

    @objc func increaseFontSize(_ sender: Any?) {
        updateFontSize(min(48.0, fontSizePt + 1.0))
    }

    @objc func decreaseFontSize(_ sender: Any?) {
        updateFontSize(max(8.0, fontSizePt - 1.0))
    }

    @objc func resetFontSize(_ sender: Any?) {
        updateFontSize(13.0)
    }

    private func updateFontSize(_ newPt: Float) {
        guard let surface else { return }
        fontSizePt = newPt
        let grid = nd7_surface_set_font_size(surface, fontSizePt)
        if grid.cols != lastGrid.cols || grid.rows != lastGrid.rows {
            lastGrid = grid
            let scale = currentScaleFactor()
            let widthPx = UInt16(min(UInt32(UInt16.max), UInt32((bounds.width * scale).rounded())))
            let heightPx = UInt16(min(UInt32(UInt16.max), UInt32((bounds.height * scale).rounded())))
            pty.resize(cols: grid.cols, rows: grid.rows, pixelWidth: widthPx, pixelHeight: heightPx)
        }
        _ = nd7_surface_render_force(surface)
    }
}
