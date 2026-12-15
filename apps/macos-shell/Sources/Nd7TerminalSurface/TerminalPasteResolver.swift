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
        " \t\n\r\"'\\$`!&*?()[]{};<>|#^".unicodeScalars
    )

    /// Escapes spaces and shell metacharacters in a POSIX file path using
    /// backslashes, leaving clean paths untouched.
    public nonisolated static func shellEscapePath(_ path: String) -> String {
        guard !path.isEmpty else { return "''" }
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
    /// shell-escaped POSIX paths.
    public nonisolated static func formatFilePaths(_ urls: [URL]) -> String? {
        let localPaths = urls
            .filter(\.isFileURL)
            .map(\.path)
            .filter { !$0.isEmpty }
        guard !localPaths.isEmpty else { return nil }
        return localPaths.map(shellEscapePath).joined(separator: " ")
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
        //    to just the bare filename without its directory path).
        if let fileURLs = readFileURLs(from: pasteboard),
           let formatted = formatFilePaths(fileURLs)
        {
            return formatted
        }

        // 2. If requested (or when no plain text string is present), materialize
        //    raw clipboard images (screenshots, Copy Image) to a PNG path.
        if preferImageOverText,
           let savedURL = saveImageIfPresent(from: pasteboard, into: imageDirectory)
        {
            return shellEscapePath(savedURL.path)
        }

        // 3. Plain text paste (normal text, code, URLs).
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return text
        }

        // 4. Raw image clipboard fallback (e.g. ⌃⌘⇧4 screenshot, Preview Copy, Chrome Copy Image).
        if let savedURL = saveImageIfPresent(from: pasteboard, into: imageDirectory) {
            return shellEscapePath(savedURL.path)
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
        if pasteboard.data(forType: .png) != nil || pasteboard.data(forType: .tiff) != nil {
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

    private static func saveImageIfPresent(
        from pasteboard: NSPasteboard,
        into directory: URL
    ) -> URL? {
        guard let pngData = extractPNGData(from: pasteboard), !pngData.isEmpty else {
            return nil
        }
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
