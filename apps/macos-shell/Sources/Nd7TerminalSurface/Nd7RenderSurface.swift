import AppKit
import CNd7Render
import Foundation
import QuartzCore

/// A terminal drawn by `nd7-render` into a `CAMetalLayer`.
///
/// The view owns the native surface and nothing else: output arrives through
/// `feed(_:)` and whatever the terminal writes back, such as a cursor position
/// report, leaves through the delegate. The process behind the terminal belongs
/// to the backend.
public final class Nd7RenderSurface: NSView, TerminalSurface {
    public weak var delegate: (any TerminalSurfaceDelegate)?

    public var view: NSView { self }

    private let metalLayer = CAMetalLayer()

    /// The native surface. Every use but `deinit` runs on the main actor with
    /// the rest of the view, and `deinit` runs when nothing else holds the view.
    private nonisolated(unsafe) var surface: OpaquePointer?

    /// The grid the native surface last reported, so the delegate hears about
    /// a resize only when the cell counts really change.
    private var grid = Nd7CellSize(cols: 0, rows: 0, cell_width_px: 0, cell_height_px: 0)

    private var renderScheduled = false
    private var lastRenderTime: UInt64 = 0

    /// The clipboard `copy(_:)` and `paste(_:)` use. A test points it at a
    /// pasteboard of its own so it leaves the user's clipboard alone.
    var pasteboard: NSPasteboard = .general

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        createSurface()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("Nd7RenderSurface is created in code, never from a nib")
    }

    deinit {
        if let surface {
            nd7_surface_free(surface)
        }
    }

    public override func makeBackingLayer() -> CALayer { metalLayer }

    // MARK: - Native surface

    private func createSurface() {
        let scale = currentScale()
        let widthPx = pixelCount(bounds.width, scale: scale)
        let heightPx = pixelCount(bounds.height, scale: scale)

        metalLayer.isOpaque = true
        metalLayer.pixelFormat = .bgra8Unorm_srgb
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: CGFloat(widthPx), height: CGFloat(heightPx))

        var config = Nd7SurfaceConfig(
            width_px: widthPx,
            height_px: heightPx,
            scale_factor: Float(scale),
            font_size_pt: 13.0,
            font_family: nil,
            scrollback_bytes: 10 * 1024 * 1024,
            option_as_alt: 0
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
                    let data = Data(UnsafeBufferPointer(start: bytes, count: Int(length)))
                    surface.delegate?.surface(surface, didProduceInput: data)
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
            pwd_changed: nil,
            bell: { userData in
                guard let userData else { return }
                MainActor.assumeIsolated {
                    let surface = Unmanaged<Nd7RenderSurface>.fromOpaque(userData)
                        .takeUnretainedValue()
                    surface.delegate?.surfaceDidRingBell(surface)
                }
            },
            desktop_notification: nil,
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
            render_hold: nil,
            progress_report: nil,
            resize_request: nil
        )

        let layerPointer = Unmanaged.passUnretained(metalLayer).toOpaque()
        guard let created = nd7_surface_new_metal(layerPointer, &config, &callbacks) else {
            fputs("nd7-render: no Metal surface; this pane stays blank\n", stderr)
            return
        }
        surface = created
        grid = nd7_surface_cell_size(created)
        _ = nd7_surface_render_force(created)
    }

    // MARK: - TerminalSurface

    public func feed(_ vtBytes: Data) {
        guard let surface, !vtBytes.isEmpty else { return }
        vtBytes.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            _ = nd7_surface_feed(surface, base, UInt(vtBytes.count))
        }
        scheduleRender()
    }

    public func resize(pixelSize: CGSize, scale: CGFloat) {
        guard let surface else { return }
        let widthPx = UInt32(max(1, pixelSize.width.rounded()))
        let heightPx = UInt32(max(1, pixelSize.height.rounded()))

        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: CGFloat(widthPx), height: CGFloat(heightPx))

        publish(nd7_surface_resize(surface, widthPx, heightPx, Float(scale)))
        _ = nd7_surface_render_force(surface)
    }

    public func setFocus(_ focused: Bool) {
        guard let surface else { return }
        nd7_surface_focus(surface, focused)
        scheduleRender()
    }

    /// Applies the part of the look the renderer takes: the font size.
    ///
    /// The font family is fixed when the surface is made, and the colors come
    /// from the terminal's own palette, so `nd7-render` has nothing to set them
    /// with.
    public func applyAppearance(_ appearance: TerminalAppearance) {
        guard let surface else { return }
        publish(nd7_surface_set_font_size(surface, Float(appearance.font.pointSize)))
        _ = nd7_surface_render_force(surface)
    }

    // MARK: - Keyboard input

    public override var acceptsFirstResponder: Bool { true }

    /// The one place that decides what text a key carries. An input method
    /// belongs in front of it, for keys that make text; control and navigation
    /// keys go straight to the encoder.
    public override func keyDown(with event: NSEvent) {
        send(event, action: event.isARepeat ? Nd7KeyAction_Repeat : Nd7KeyAction_Press,
             text: event.characters ?? "")
    }

    /// Hands the key to `nd7-render`, which encodes it and gives the bytes
    /// back through `write_pty`, and so to the delegate.
    private func send(_ event: NSEvent, action: Nd7KeyAction, text: String) {
        guard let surface else { return }

        let mods = KeyMapping.modifiers(from: event.modifierFlags)
        // With Ctrl held, pass no text: nd7term encodes the control sequence
        // itself, rather than taking the raw control character the layout made.
        let typed = (mods & KeyMapping.modCtrl) == 0 ? text : ""
        let bytes = Array(typed.utf8)
        let consumed: UInt16 = (!bytes.isEmpty && (mods & KeyMapping.modShift) != 0)
            ? KeyMapping.modShift
            : 0

        bytes.withUnsafeBufferPointer { buffer in
            var keyEvent = Nd7KeyEvent(
                action: action,
                key: KeyMapping.physicalKey(from: event.keyCode),
                mods: mods,
                consumed_mods: consumed,
                composing: false,
                utf8: buffer.baseAddress,
                utf8_len: UInt(buffer.count),
                unshifted_codepoint: KeyMapping.unshiftedCodepoint(from: event)
            )
            _ = nd7_surface_key(surface, &keyEvent)
        }
    }

    // MARK: - Mouse input

    public override func mouseDown(with event: NSEvent) {
        // The pane has no other way to learn it was clicked: the surface sits
        // over the whole pane, so the click stops here.
        delegate?.surfaceDidReceiveClick(self)
        sendMouse(event, action: Nd7MouseAction_Press, button: Nd7MouseButton_Left)
    }

    public override func mouseDragged(with event: NSEvent) {
        sendMouse(event, action: Nd7MouseAction_Motion, button: Nd7MouseButton_Left)
    }

    public override func mouseUp(with event: NSEvent) {
        sendMouse(event, action: Nd7MouseAction_Release, button: Nd7MouseButton_Left)
    }

    public override func mouseMoved(with event: NSEvent) {
        sendMouse(event, action: Nd7MouseAction_Motion, button: Nd7MouseButton_None)
    }

    public override func rightMouseDown(with event: NSEvent) {
        sendMouse(event, action: Nd7MouseAction_Press, button: Nd7MouseButton_Right)
    }

    public override func rightMouseUp(with event: NSEvent) {
        sendMouse(event, action: Nd7MouseAction_Release, button: Nd7MouseButton_Right)
    }

    public override func otherMouseDown(with event: NSEvent) {
        sendMouse(event, action: Nd7MouseAction_Press, button: Nd7MouseButton_Middle)
    }

    public override func otherMouseUp(with event: NSEvent) {
        sendMouse(event, action: Nd7MouseAction_Release, button: Nd7MouseButton_Middle)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        // A trackpad reports pixels and a wheel reports lines, so the precise
        // deltas are scaled down; either way a gesture small enough to round
        // to nothing still moves one line, in its own direction.
        let delta = event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY / 10
            : event.scrollingDeltaY
        let lines = Int32((-delta).rounded(.towardZero))
        let scrolled = lines != 0 ? lines : (delta > 0 ? -1 : (delta < 0 ? 1 : 0))
        guard scrolled != 0 else { return }

        let point = pixelPoint(of: event)
        let mods = KeyMapping.modifiers(from: event.modifierFlags)
        if nd7_surface_scroll(surface, scrolled, mods, point.x, point.y) {
            scheduleRender()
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
                options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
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
        let local = convert(event.locationInWindow, from: nil)
        let scale = currentScale()
        return (Float(local.x * scale), Float((bounds.height - local.y) * scale))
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

    /// Sends the clipboard's text to the terminal, bracketed when the program
    /// running in it asked for that.
    @objc public func paste(_ sender: Any?) {
        guard let surface, let text = pasteboard.string(forType: .string) else { return }
        Array(text.utf8).withUnsafeBufferPointer { buffer in
            _ = nd7_surface_paste(surface, buffer.baseAddress, UInt(buffer.count))
        }
    }

    public override func selectAll(_ sender: Any?) {
        guard let surface else { return }
        nd7_surface_select_all(surface)
        scheduleRender()
    }

    // MARK: - AppKit geometry

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resizeToBounds()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeToBounds()
    }

    private func resizeToBounds() {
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

    private func publish(_ newGrid: Nd7CellSize) {
        guard newGrid.cols != grid.cols || newGrid.rows != grid.rows else { return }
        grid = newGrid
        delegate?.surface(self, didResizeGridToColumns: Int(newGrid.cols), rows: Int(newGrid.rows))
    }

    // MARK: - Rendering

    /// Presents straight away when the surface has been quiet, so a keystroke
    /// echoes with nothing added to it, and coalesces chunks that arrive within
    /// 2 ms, so heavy output does not cost a frame per chunk.
    private func scheduleRender() {
        guard let surface, !renderScheduled else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        if now &- lastRenderTime >= 2_000_000 {
            lastRenderTime = now
            _ = nd7_surface_render(surface)
            return
        }

        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let surface = self.surface else { return }
                self.renderScheduled = false
                self.lastRenderTime = DispatchTime.now().uptimeNanoseconds
                _ = nd7_surface_render(surface)
            }
        }
    }
}

/// Makes the `nd7-render` surfaces the shell puts in its panes.
public final class Nd7RenderSurfaceFactory: TerminalSurfaceFactory {
    public init() {}

    /// The surface only draws, so neither the block nor its directory reaches
    /// it: the backend runs the block's process and feeds the output in.
    public func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
        Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
    }
}
