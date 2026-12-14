import Foundation

/// What an audit entry records, named as the server names it on the wire.
public enum AuditKind: String, Hashable, Sendable {
    /// A block started.
    case spawn

    /// A client asked the server to change something.
    case apiCall = "api_call"
}

/// One line of the audit timeline.
///
/// `nd7d` keeps the real log and chains it with BLAKE3; `nd7 verify` checks
/// that chain. This is the copy the UI shows, so it carries no hashes.
public struct AuditEntry: Identifiable, Hashable, Sendable {
    /// Where the entry sits in the log, counting from 1.
    public let seq: Int

    public let timestamp: Date
    public let kind: AuditKind

    /// The entry's details, such as `method`, `block` or `cwd`.
    public let fields: [String: String]

    public var id: Int { seq }

    public init(seq: Int, timestamp: Date, kind: AuditKind, fields: [String: String]) {
        self.seq = seq
        self.timestamp = timestamp
        self.kind = kind
        self.fields = fields
    }
}
