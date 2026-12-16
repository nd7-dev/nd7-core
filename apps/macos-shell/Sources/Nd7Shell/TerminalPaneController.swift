import AppKit
import Foundation

import Nd7CoreModel
import Nd7TerminalSurface

/// One pane: a block's terminal surface on one side, the backend on the
/// other. Output the backend delivers reaches the surface; what the surface
/// reports — keystrokes, a new grid, a new title — goes back to the backend.
///
/// The pane keeps nothing of its own about the terminal. Whatever the surface
/// cannot answer itself, the backend answers.
@MainActor
public final class TerminalPaneController: TerminalSurfaceDelegate {
    /// The block this pane shows.
    public let block: BlockID

    /// The view to put in the pane.
    public var view: NSView { surface.view }

    /// Called when the user clicks in the pane. Giving the pane the focus
    /// takes it from the others, so whoever holds all of them does it.
    public var onClick: (() -> Void)?

    /// Called when the program inside this pane emits an `OSC 9` or `OSC 777`
    /// desktop notification.
    public var onDesktopNotification: ((BlockID, String, String) -> Void)?

    /// Called when the program inside this pane rings the terminal bell (`BEL`, `\x07`).
    public var onBell: ((BlockID) -> Void)?

    /// Called when the pane's scrollback offset changes (`0` = live bottom).
    public var onScrollOffsetChanged: ((Int) -> Void)?

    /// Called when the user `⌘`-clicks a URL or file path inside this pane.
    public var onOpenLink: ((String, Bool) -> Void)?

    /// Called when the user right-clicks (or `Shift+Right-Clicks` in mouse-reporting apps) inside this pane.
    public var onContextMenuRequest: ((NSPoint, String?, Bool) -> NSMenu?)?

    /// Called when the pane wants to show a brief HUD toast (e.g. remote file upload progress/status).
    public var onToast: ((String, String) -> Void)?

    public var hasActiveSelection: Bool { surface.hasActiveSelection }
    public var scrollLinesAboveBottom: Int { surface.scrollLinesAboveBottom }

    public func scrollToBottom() {
        surface.scrollToBottom()
    }

    @discardableResult
    public func search(query: String, caseSensitive: Bool) -> (total: Int, current: Int) {
        surface.search(query: query, caseSensitive: caseSensitive)
    }

    @discardableResult
    public func stepSearch(forward: Bool) -> (total: Int, current: Int) {
        surface.stepSearch(forward: forward)
    }

    public func clearSearch() {
        surface.clearSearch()
    }

    private let backend: any Nd7Backend
    private let surface: any TerminalSurface
    private var subscription: OutputSubscription?
    private var lastSurfaceFocus: Bool?

    public init(backend: any Nd7Backend, block: BlockID, factory: any TerminalSurfaceFactory) {
        self.backend = backend
        self.block = block
        let directory = backend.sessions
            .flatMap(\.windows)
            .compactMap { $0.blocks[block]?.workingDirectory }
            .first
        self.surface = factory.makeSurface(
            blockID: block.rawValue, workingDirectory: directory ?? ""
        )

        surface.delegate = self
        subscription = backend.subscribeToOutput(of: block) { [weak self] data in
            self?.surface.feed(data)
        }
    }

    /// Updates the terminal surface's DECSET 1004 focus state only when it
    /// actually changes so background layout passes never spam `CSI I`/`CSI O`.
    public func setSurfaceFocus(_ focused: Bool) {
        guard lastSurfaceFocus != focused else { return }
        lastSurfaceFocus = focused
        surface.setFocus(focused)
    }

    /// Gives the pane the focus or takes it away, and tells the backend when
    /// it is the pane the user is in.
    public func setFocus(_ focused: Bool, windowActive: Bool = true) {
        setSurfaceFocus(focused && windowActive)
        if focused {
            backend.focusBlock(block)
        }
    }

    /// Applies a new terminal look (theme colors, font size, cursor style).
    public func applyAppearance(_ appearance: TerminalAppearance) {
        surface.applyAppearance(appearance)
    }

    /// Forces an immediate Metal frame render before a window or split
    /// crossfade begins so a newly attached pane never flashes a stale drawable.
    public func prepareForDisplay() {
        (surface as? Nd7RenderSurface)?.renderForced()
    }

    /// Stops listening to the block. Whoever made the pane calls this: the
    /// subscription belongs to the main actor and `deinit` does not run on it,
    /// so the pane cannot let go of it on its own.
    public func close() {
        subscription?.cancel()
        subscription = nil
        surface.delegate = nil
        surface.invalidate()
        onClick = nil
        onDesktopNotification = nil
        onBell = nil
        onScrollOffsetChanged = nil
        onOpenLink = nil
        onContextMenuRequest = nil
        onToast = nil
    }

    // MARK: - TerminalSurfaceDelegate

    public func surface(_ surface: any TerminalSurface, didProduceInput data: Data) {
        backend.sendInput(data, to: block)
    }

    public func surface(
        _ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int
    ) {
        let cellPx = surface.cellPixelSize
        backend.resizeBlock(
            block,
            to: GridSize(
                columns: columns,
                rows: rows,
                cellWidthPx: cellPx?.width,
                cellHeightPx: cellPx?.height
            )
        )
    }

    public func surface(_ surface: any TerminalSurface, didChangeTitle title: String) {
        backend.setLabel(title, forBlock: block)
    }

    public func surface(_ surface: any TerminalSurface, didChangeWorkingDirectory path: String) {
        backend.setWorkingDirectory(path, forBlock: block)
    }

    public func surfaceDidRingBell(_ surface: any TerminalSurface) {
        if let onBell {
            onBell(block)
        } else {
            NSSound.beep()
        }
    }

    public func surfaceDidReceiveClick(_ surface: any TerminalSurface) {
        onClick?()
    }

    /// Only the pane holding the keyboard in the key window may set the
    /// clipboard, and only up to 1 MiB. A block running out of sight could
    /// otherwise swap in a command for the user to paste somewhere else. AppKit
    /// is asked at the moment of the write, so no focus flag can go stale.
    public func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String) {
        guard let window = view.window, window.isKeyWindow, window.firstResponder === view,
              text.utf8.count <= 1 << 20
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Nothing a block runs gets to read the clipboard: OSC 52 reads are
    /// refused, whoever asks.
    public func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String? {
        nil
    }

    /// Opens web and mail links only. The link comes from whatever runs in the
    /// block, so a `file:` URL or an app's own scheme could launch a program.
    public func surface(_ surface: any TerminalSurface, didClickLink url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme)
        else { return }
        NSWorkspace.shared.open(url)
    }

    public func surface(
        _ surface: any TerminalSurface,
        didReceiveDesktopNotification title: String,
        body: String
    ) {
        onDesktopNotification?(block, title, body)
    }

    public func surface(_ surface: any TerminalSurface, didChangeScrollOffset linesAboveBottom: Int) {
        onScrollOffsetChanged?(linesAboveBottom)
    }

    public func surface(
        _ surface: any TerminalSurface,
        didRequestOpenLink target: String,
        isFilePath: Bool
    ) {
        if let onOpenLink {
            onOpenLink(target, isFilePath)
        } else if !isFilePath, let url = URL(string: target) {
            self.surface(surface, didClickLink: url)
        }
    }

    public func surface(
        _ surface: any TerminalSurface,
        contextMenuAt point: NSPoint,
        linkTarget: String?,
        isFilePath: Bool
    ) -> NSMenu? {
        onContextMenuRequest?(point, linkTarget, isFilePath)
    }

    public func surfaceRemoteHostLabel(_ surface: any TerminalSurface) -> String? {
        backend.hostName(forBlock: block)
    }

    public func surface(
        _ surface: any TerminalSurface,
        didRequestFileTransfer items: [StagedDropItem]
    ) -> Bool {
        guard !items.isEmpty, let host = backend.hostName(forBlock: block) else {
            return false
        }

        let uploadItems: [RemoteUploadItem] = items.map { item in
            switch item.source {
            case let .fileURL(url, isEphemeralCopy):
                RemoteUploadItem(
                    filename: item.filename,
                    source: .fileURL(url, deleteAfterUpload: isEphemeralCopy)
                )
            case let .imageData(data):
                RemoteUploadItem(filename: item.filename, source: .data(data))
            }
        }

        var lastProgressToastAt = Date.distantPast
        let toastCallback = onToast
        let firstName: String = {
            guard let first = items.first else { return "file" }
            if case .imageData = first.source {
                return "image"
            }
            return first.filename
        }()
        let fileCount = items.count

        if fileCount > 1 {
            toastCallback?("arrow.up.circle", "Uploading \(fileCount) files → \(host)…")
        }

        backend.uploadFiles(
            uploadItems,
            toBlock: block,
            onProgress: { progress in
                // Show live progress toast for files >= 1 MiB, throttled to ~4 Hz.
                guard progress.totalBytes >= 1_048_576 else { return }
                let now = Date()
                guard now.timeIntervalSince(lastProgressToastAt) >= 0.25 else { return }
                lastProgressToastAt = now
                let pct = Int((progress.fraction * 100.0).rounded())
                toastCallback?(
                    "arrow.up.circle",
                    "Uploading \(progress.filename) → \(host) (\(pct)%)"
                )
            },
            completion: { result in
                switch result {
                case let .success(paths):
                    let label = paths.count == 1
                        ? "Uploaded \(firstName) → \(host)"
                        : "Uploaded \(paths.count) files → \(host)"
                    toastCallback?("checkmark.circle", label)
                case let .failure(error):
                    toastCallback?("exclamationmark.triangle", error.localizedDescription)
                }
            }
        )
        return true
    }
}
