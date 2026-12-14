import Foundation

/// The same path written one way: `~` expanded with the given home directory,
/// `.` and `..` worked out, repeated and trailing slashes dropped.
///
/// A `..` never climbs above the root. A path that is neither absolute nor
/// under `~` is left relative, and `~other` is left alone.
public func canonicalPath(_ path: String, homeDirectory: String) -> String {
    let expanded: String
    if path == "~" {
        expanded = homeDirectory
    } else if path.hasPrefix("~/") {
        expanded = homeDirectory + "/" + path.dropFirst(2)
    } else {
        expanded = path
    }

    let isAbsolute = expanded.hasPrefix("/")
    var parts: [Substring] = []
    for part in expanded.split(separator: "/") {
        switch part {
        case ".":
            continue
        case "..":
            if let last = parts.last, last != ".." {
                parts.removeLast()
            } else if !isAbsolute {
                parts.append(part)
            }
        default:
            parts.append(part)
        }
    }

    let joined = parts.joined(separator: "/")
    return isAbsolute ? "/" + joined : joined
}

/// The paths no permission request may widen, whatever the agent says: the
/// sandbox's own state and the agent config files that decide what runs.
public func immutableFloorPaths(homeDirectory: String) -> [String] {
    let home = canonicalPath(homeDirectory, homeDirectory: homeDirectory)
    return [
        home + "/.nd7",
        home + "/.local/state/nd7",
        home + "/.claude/settings.json",
        home + "/.codex/config.toml",
        home + "/.codex/hooks.json",
    ]
}

/// Whether a path touches an immutable floor path: it is one, sits under one,
/// or holds one, so granting it would widen the floor. `/` and `~` hold them
/// all.
///
/// The check fails closed. The path is canonicalized first, so
/// `~/foo/../.nd7/x` is caught; symlinks are resolved on both sides, so a link
/// to `~/.nd7` is caught; the comparison ignores case and Unicode spelling,
/// because the disk does too; and a path that is still relative after `~`
/// expansion is refused, since there is no saying where it lands.
public func isImmutableFloorPath(_ path: String, homeDirectory: String) -> Bool {
    let canonical = canonicalPath(path, homeDirectory: homeDirectory)
    guard canonical.hasPrefix("/") else { return true }

    let requested = comparablePath(canonical)
    return immutableFloorPaths(homeDirectory: homeDirectory)
        .map(comparablePath)
        .contains { floor in
            requested.hasPrefix(floor) || floor.hasPrefix(requested)
        }
}

/// A path in the form two paths may be compared in: symlinks resolved, case
/// and Unicode spelling folded away, and a trailing slash so that a prefix
/// match only ever matches whole segments.
private func comparablePath(_ path: String) -> String {
    let resolved = resolvingSymlinks(path)
    let folded = resolved.precomposedStringWithCanonicalMapping
        .folding(options: .caseInsensitive, locale: nil)
    return folded.hasSuffix("/") ? folded : folded + "/"
}

/// `path` with its longest existing prefix resolved through symlinks and the
/// rest, which is not on disk yet, put back on the end.
private func resolvingSymlinks(_ path: String) -> String {
    var prefix = path
    var remainder: [Substring] = []
    while true {
        if let resolved = realpath(prefix, nil) {
            defer { free(resolved) }
            let base = String(cString: resolved)
            guard !remainder.isEmpty else { return base }
            return (base == "/" ? "" : base) + "/" + remainder.joined(separator: "/")
        }
        guard prefix != "/", let slash = prefix.lastIndex(of: "/") else { return path }
        remainder.insert(prefix[prefix.index(after: slash)...], at: 0)
        prefix = slash == prefix.startIndex ? "/" : String(prefix[..<slash])
    }
}
