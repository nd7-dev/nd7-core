import AppKit
import Foundation
import UniformTypeIdentifiers

/// Resolves clipboard paste (`⌘V`) and Finder drag-and-drop payloads into
/// terminal-ready strings:
///
/// 1. **File URLs** (one or more files/folders copied or dragged from Finder)
///    take precedence over `.string` (because Finder also places the bare
///    filename in `.string`) and are shell-escaped and space-separated.
/// 2. **Plain text** (`NSPasteboard.PasteboardType.string`) is passed through
///    verbatim.
/// 3. **Raw clipboard images** (macOS `⌃⌘⇧4` screenshots, Copy Image from
///    browsers/Preview/Figma, dragged image data) are materialized as PNG files
///    in `/tmp/aim-paste/` (readable inside the `nd7d` Seatbelt sandbox) so
///    coding agents (Claude Code, Antigravity, Codex, Gemini, OpenCode) and
///    shells can inspect them directly.
/// 4. **Non-file URLs** fall back to `url.absoluteString`.
/// One dropped or pasted file/image item captured synchronously from an
/// `NSPasteboard` so asynchronous remote uploads never lose AppKit read grants.
public struct StagedDropItem: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// A local file URL. When `isEphemeralCopy` is `true`, the file was
        /// snapshotted into a temp directory during `performDragOperation` and
        /// should be deleted after upload completes.
        case fileURL(URL, isEphemeralCopy: Bool)
        /// Raw PNG image bytes captured directly from clipboard/drag pasteboard.
        case imageData(Data)
    }

    public let filename: String
    public let source: Source

    public init(filename: String, source: Source) {
        self.filename = filename
        self.source = source
    }
}

/// Structured result of inspecting an `NSPasteboard` for terminal paste or drop.
public enum TerminalPastePayload: Equatable, Sendable {
    case text(String)
    case files([StagedDropItem])
}

@MainActor
public enum TerminalPasteResolver {
    /// Default directory for materialized clipboard images. Lives under `/tmp`
    /// so every sandboxed `nd7d` block has read access.
    public static let defaultImageDirectory = URL(
        fileURLWithPath: "/tmp/aim-paste",
        isDirectory: true
    )

    /// Supported pasteboard types for terminal drag-and-drop from Finder and
    /// external apps. Intentionally excludes `.data` so internal sidebar
    /// drag-and-drop items never drop onto terminals.
    public static let draggedTypes: [NSPasteboard.PasteboardType] = [
        .fileURL,
        .png,
        .tiff,
        .string,
        .URL,
    ]

    /// Characters that require backslash-escaping in POSIX/fish shells and
    /// agent file-path parsers (matching Terminal.app, iTerm2, and Ghostty).
    private nonisolated static let escapableScalars: Set<UnicodeScalar> = Set(
        " \"'\\$`!&*?()[]{};<>|#^".unicodeScalars
    )

    /// Escapes spaces and shell metacharacters in a POSIX file path using
    /// backslashes, leaving clean paths untouched. Paths containing ASCII
    /// control characters (including `\n`, `\r`, `\t`, or `0x7F`) are wrapped in
    /// POSIX single quotes so `\` + newline is never interpreted as a shell
    /// line continuation (matching `Nd7dFileUploader.shellEscapePOSIXPath`).
    public nonisolated static func shellEscapePath(_ path: String) -> String {
        guard !path.isEmpty else { return "''" }
        if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var out = String()
        out.reserveCapacity(path.count + 8)
        for scalar in path.unicodeScalars {
            if escapableScalars.contains(scalar) {
                out.append("\\")
            }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Formats one or more local file URLs into a space-separated string of
    /// shell-escaped POSIX paths with a trailing space so consecutive drops or
    /// follow-up typing never glue onto the end of a path.
    public nonisolated static func formatFilePaths(_ urls: [URL]) -> String? {
        let localPaths = urls
            .filter(\.isFileURL)
            .map(\.path)
            .filter { !$0.isEmpty }
        guard !localPaths.isEmpty else { return nil }
        return localPaths.map(shellEscapePath).joined(separator: " ") + " "
    }

    /// Returns `true` when `url` points into a macOS ephemeral/sandbox-staged
    /// temporary directory (such as `NSIRD_screencaptureui_*` floating
    /// screenshot thumbnails, Mail/Preview/QuickLook temp drops under
    /// `/var/folders/.../T/TemporaryItems/`) that child processes inside `nd7d`
    /// cannot open directly.
    public nonisolated static func isEphemeralStagingFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        return path.contains("/TemporaryItems/")
            || path.contains("/NSIRD_")
            || path.hasPrefix("/var/folders/")
            || path.hasPrefix("/private/var/folders/")
    }

    /// Returns `true` when `pasteboard` carries any content supported for
    /// dropping onto a terminal surface (files, images, text, or URLs).
    public static func canAcceptDrop(from pasteboard: NSPasteboard) -> Bool {
        if let urls = readFileURLs(from: pasteboard), !urls.isEmpty {
            return true
        }
        if hasImageData(in: pasteboard) {
            return true
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return true
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           !urls.isEmpty
        {
            return true
        }
        return false
    }

    /// Counts file/image items on `pasteboard` (for drag-over pill badges like
    /// `"Upload 3 files to jupiter"`). Returns `0` for plain text drags.
    public static func fileDropCount(from pasteboard: NSPasteboard) -> Int {
        if let urls = readFileURLs(from: pasteboard), !urls.isEmpty {
            return urls.count
        }
        if hasImageData(in: pasteboard) {
            return 1
        }
        return 0
    }

    /// Resolves `pasteboard` into a structured payload distinguishing plain text
    /// (always pasted synchronously) from file/image items (which remote panes
    /// upload asynchronously over Aim Roam).
    ///
    /// Ephemeral macOS drop files (`NSIRD_screencaptureui_*`, QuickLook temp
    /// items) are snapshotted synchronously here while AppKit holds the drop
    /// read grant; raw clipboard images are captured as in-memory PNG `Data`.
    public static func resolvePastePayload(
        from pasteboard: NSPasteboard,
        imageDirectory: URL = defaultImageDirectory,
        preferImageOverText: Bool = false
    ) -> TerminalPastePayload? {
        if let fileURLs = readFileURLs(from: pasteboard) {
            let items: [StagedDropItem] = fileURLs.compactMap { url in
                guard url.isFileURL, !url.path.isEmpty else { return nil }
                let originalName = url.lastPathComponent.isEmpty ? "upload.bin" : url.lastPathComponent
                if isEphemeralStagingFile(url),
                   let copied = copyEphemeralFile(url, into: imageDirectory)
                {
                    return StagedDropItem(
                        filename: originalName,
                        source: .fileURL(copied, isEphemeralCopy: true)
                    )
                }
                return StagedDropItem(
                    filename: originalName,
                    source: .fileURL(url, isEphemeralCopy: false)
                )
            }
            if !items.isEmpty {
                return .files(items)
            }
        }

        if preferImageOverText,
           let pngData = extractPNGData(from: pasteboard),
           !pngData.isEmpty
        {
            return .files([
                StagedDropItem(filename: makeImageFilename(), source: .imageData(pngData)),
            ])
        }

        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return .text(text)
        }

        if let pngData = extractPNGData(from: pasteboard), !pngData.isEmpty {
            return .files([
                StagedDropItem(filename: makeImageFilename(), source: .imageData(pngData)),
            ])
        }

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           let first = urls.first
        {
            return .text(first.absoluteString)
        }

        return nil
    }

    /// Formats already-staged file/image items into space-separated shell-escaped
    /// local paths (saving `.imageData` PNGs into `imageDirectory` and reusing
    /// existing `.fileURL` paths without re-copying ephemeral staging files).
    public static func formatStagedItems(
        _ items: [StagedDropItem],
        imageDirectory: URL = defaultImageDirectory
    ) -> String? {
        let urls: [URL] = items.compactMap { item in
            switch item.source {
            case let .fileURL(url, _):
                return url
            case let .imageData(pngData):
                return savePNGData(pngData, into: imageDirectory)
            }
        }
        return formatFilePaths(urls)
    }

    /// Resolves `pasteboard` into the exact UTF-8 string to hand to
    /// `nd7_surface_paste`.
    ///
    /// - Parameters:
    ///   - pasteboard: Source pasteboard (`.general` for `⌘V` or `draggingPasteboard` for drops).
    ///   - imageDirectory: Directory where raw clipboard images are written as PNGs.
    ///   - preferImageOverText: When `true` (e.g. external drag containing both image data and an
    ///     HTML/URL text representation), prefer materializing the image if no file URLs exist.
    public static func resolvePasteText(
        from pasteboard: NSPasteboard,
        imageDirectory: URL = defaultImageDirectory,
        preferImageOverText: Bool = false
    ) -> String? {
        // 1. Finder file URLs ALWAYS win over `.string` (Finder sets `.string`
        //    to just the bare filename without its directory path). Ephemeral
        //    macOS drop-staging files (e.g. `NSIRD_screencaptureui_*` floating
        //    screenshot thumbnails) are materialized into `imageDirectory` while
        //    Aim holds the drop read grant so sandboxed agents can open them.
        if let fileURLs = readFileURLs(from: pasteboard) {
            let materialized = fileURLs.map { url -> URL in
                if isEphemeralStagingFile(url),
                   let copied = copyEphemeralFile(url, into: imageDirectory)
                {
                    return copied
                }
                return url
            }
            if let formatted = formatFilePaths(materialized) {
                return formatted
            }
        }

        // 2. If requested (or when no plain text string is present), materialize
        //    raw clipboard images (screenshots, Copy Image) to a PNG path.
        if preferImageOverText,
           let savedURL = saveImageIfPresent(from: pasteboard, into: imageDirectory)
        {
            return shellEscapePath(savedURL.path) + " "
        }

        // 3. Plain text paste (normal text, code, URLs — no trailing space).
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return text
        }

        // 4. Raw image clipboard fallback (e.g. ⌃⌘⇧4 screenshot, Preview Copy, Chrome Copy Image).
        if let savedURL = saveImageIfPresent(from: pasteboard, into: imageDirectory) {
            return shellEscapePath(savedURL.path) + " "
        }

        // 5. Non-file URL fallback.
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           let first = urls.first
        {
            return first.absoluteString
        }

        return nil
    }

    // MARK: - Private helpers

    private static func readFileURLs(from pasteboard: NSPasteboard) -> [URL]? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
              !urls.isEmpty
        else {
            return nil
        }
        return urls
    }

    private static func hasImageData(in pasteboard: NSPasteboard) -> Bool {
        if pasteboard.availableType(from: [.png, .tiff]) != nil {
            return true
        }
        return pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    private static func extractPNGData(from pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:])
        {
            return png
        }
        if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let image = images.first,
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            return rep.representation(using: .png, properties: [:])
        }
        return nil
    }

    private static func copyEphemeralFile(_ sourceURL: URL, into directory: URL) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        do {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            pruneExpiredImages(in: directory, maxAge: 24 * 60 * 60)

            let ext = sourceURL.pathExtension
            let rawStem = sourceURL.deletingPathExtension().lastPathComponent
            let cleanStem = rawStem
                .map { ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") ? $0 : "-" }
                .reduce(into: "") { acc, ch in
                    if !(ch == "-" && acc.last == "-") { acc.append(ch) }
                }
                .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
            let stem = cleanStem.isEmpty ? "file" : String(cleanStem.prefix(48))
            let suffix = String(UUID().uuidString.prefix(6)).lowercased()
            let filename = ext.isEmpty
                ? "paste-\(stem)-\(suffix)"
                : "paste-\(stem)-\(suffix).\(ext)"
            let destURL = directory.appendingPathComponent(filename)

            // Copy raw bytes into a fresh file (without inheriting macOS
            // screencaptureui/sandbox ACLs or quarantine xattrs).
            let data = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
            try data.write(to: destURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
            return destURL
        } catch {
            fputs(
                "aim: failed to copy ephemeral drop \(sourceURL.lastPathComponent): \(error.localizedDescription)\n",
                stderr
            )
            return nil
        }
    }

    private static func saveImageIfPresent(
        from pasteboard: NSPasteboard,
        into directory: URL
    ) -> URL? {
        guard let pngData = extractPNGData(from: pasteboard), !pngData.isEmpty else {
            return nil
        }
        return savePNGData(pngData, into: directory)
    }

    private static func savePNGData(_ pngData: Data, into directory: URL) -> URL? {
        guard !pngData.isEmpty else { return nil }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            pruneExpiredImages(in: directory, maxAge: 24 * 60 * 60)

            let filename = makeImageFilename()
            let destURL = directory.appendingPathComponent(filename)
            try pngData.write(to: destURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
            return destURL
        } catch {
            fputs("aim: failed to save pasted image: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    private static func makeImageFilename(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        return "paste-\(stamp)-\(suffix).png"
    }

    private static func pruneExpiredImages(in directory: URL, maxAge: TimeInterval) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-maxAge)
        for url in entries where url.lastPathComponent.hasPrefix("paste-") {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values?.contentModificationDate, modified < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }
}
