/// An immutable id of the form `<prefix>:<uuidv7>`, such as
/// `block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e55`.
public protocol Nd7TypedID: Hashable, Sendable, CustomStringConvertible {
    /// The word before the colon, such as `block`.
    static var prefix: String { get }

    var rawValue: String { get }
    init(rawValue: String)
}

extension Nd7TypedID {
    /// Makes a fresh id.
    public init() {
        self.init(rawValue: "\(Self.prefix):\(UUIDv7.string())")
    }

    public var description: String { rawValue }
}

public struct SessionID: Nd7TypedID {
    public static let prefix = "session"
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public struct WindowID: Nd7TypedID {
    public static let prefix = "window"
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public struct BlockID: Nd7TypedID {
    public static let prefix = "block"
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public struct SplitID: Nd7TypedID {
    public static let prefix = "split"
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public struct RequestID: Nd7TypedID {
    public static let prefix = "request"
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public struct GrantID: Nd7TypedID {
    public static let prefix = "grant"
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}
