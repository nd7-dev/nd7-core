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
            title_changed: nil,
            pwd_changed: nil,
            bell: nil,
            desktop_notification: nil,
            clipboard_write: nil,
            clipboard_read: nil,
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
