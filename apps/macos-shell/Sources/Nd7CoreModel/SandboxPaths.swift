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

/// Whether a path is one of the immutable floor paths, or sits under one.
/// The path is canonicalized first, so `~/foo/../.nd7/x` is caught.
public func isImmutableFloorPath(_ path: String, homeDirectory: String) -> Bool {
    let canonical = canonicalPath(path, homeDirectory: homeDirectory)
    return immutableFloorPaths(homeDirectory: homeDirectory).contains { floor in
        canonical == floor || canonical.hasPrefix(floor + "/")
    }
}
