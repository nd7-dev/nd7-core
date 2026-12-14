import Foundation

/// What an agent is asking for (F6).
public enum PermissionKind: Hashable, Sendable {
    case writeAccess(path: String)
    case blockAccess(target: BlockID, capabilities: Set<BlockCapability>)
    case openURL(URL)
}

/// How long an approval lasts.
public enum PermissionScope: Hashable, Sendable {
    /// One command, claimed once and then gone.
    case once

    case ttl(TimeInterval)

    /// Until the owner revokes it.
    case session
}

/// Where a request stands.
public enum PermissionStatus: Hashable, Sendable {
    case pending
    case approved(scope: PermissionScope)
    case denied
    case cancelled
    case timedOut
}

/// One agent's request for permission, held open until it is answered.
///
/// Everything but `reason` is a fact the server checked. `reason` is the
/// agent's own text: it is sanitized here and must be shown as untrusted.
public struct PermissionRequest: Identifiable, Hashable, Sendable {
    /// How long a request waits for an answer before it fails closed.
    public static let defaultPendingTimeout: TimeInterval = 4 * 60 * 60

    public let id: RequestID
    public let blockID: BlockID
    public let sessionID: SessionID
    public let kind: PermissionKind

    /// The path, block or URL the request resolves to, as the server reads it.
    public let canonicalTarget: String

    public let requestedScope: PermissionScope

    /// The agent's justification, sanitized.
    public let reason: String

    public let createdAt: Date

    /// When the request times out. Four hours after it opened by default, so
    /// a request survives a trip away from the desk.
    public let deadline: Date

    public var status: PermissionStatus

    public init(
        id: RequestID = RequestID(),
        blockID: BlockID,
        sessionID: SessionID,
        kind: PermissionKind,
        canonicalTarget: String,
        requestedScope: PermissionScope,
        reason: String,
        createdAt: Date,
        deadline: Date? = nil,
        status: PermissionStatus = .pending
    ) {
        self.id = id
        self.blockID = blockID
        self.sessionID = sessionID
        self.kind = kind
        self.canonicalTarget = canonicalTarget
        self.requestedScope = requestedScope
        self.reason = sanitizedPermissionReason(reason)
        self.createdAt = createdAt
        self.deadline = deadline
            ?? createdAt.addingTimeInterval(PermissionRequest.defaultPendingTimeout)
        self.status = status
    }
}

/// Makes an agent's justification safe to show: control characters and runs of
/// whitespace become single spaces, the ends are trimmed, and the text is cut
/// to 512 UTF-8 bytes on a character boundary.
public func sanitizedPermissionReason(_ reason: String) -> String {
    let byteCap = 512

    var collapsed = ""
    var pendingSpace = false
    for character in reason {
        let isBlank = character.unicodeScalars.allSatisfy {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespaces.contains($0)
        }
        if isBlank {
            pendingSpace = !collapsed.isEmpty
            continue
        }
        if pendingSpace {
            collapsed.append(" ")
            pendingSpace = false
        }
        collapsed.append(character)
    }

    guard collapsed.utf8.count > byteCap else { return collapsed }

    var capped = ""
    var bytes = 0
    for character in collapsed {
        let size = String(character).utf8.count
        guard bytes + size <= byteCap else { break }
        capped.append(character)
        bytes += size
    }
    return capped
}
