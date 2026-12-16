import Foundation

/// A parsed TOML value.
public indirect enum TomlValue: Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([TomlValue])
    case table([String: TomlValue])

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        if case let .int(v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case let .double(v): v
        case let .int(v): Double(v)
        default: nil
        }
    }

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    public var arrayValue: [TomlValue]? {
        if case let .array(v) = self { return v }
        return nil
    }

    public var tableValue: [String: TomlValue]? {
        if case let .table(v) = self { return v }
        return nil
    }
}

/// Syntax error reported by `TomlParser`.
public struct TomlParseError: Error, Equatable, Sendable, CustomStringConvertible {
    public let line: Int
    public let message: String

    public init(line: Int, message: String) {
        self.line = line
        self.message = message
    }

    public var description: String {
        "line \(line): \(message)"
    }
}

/// Zero-dependency TOML parser supporting tables (`[section]`), `#` comments,
/// quoted and literal strings, integers, floats, booleans, multi-line arrays,
/// dotted keys, and inline tables.
public struct TomlParser {
    private let chars: [Character]
    private var index = 0
    private var line = 1

    public static func parse(_ source: String) throws -> [String: TomlValue] {
        var parser = TomlParser(source)
        return try parser.parseDocument()
    }

    private init(_ source: String) {
        self.chars = Array(source.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    private var isAtEnd: Bool { index >= chars.count }
    private var current: Character { chars[index] }

    private mutating func advance() -> Character {
        let ch = chars[index]
        index += 1
        if ch == "\n" { line += 1 }
        return ch
    }

    private mutating func parseDocument() throws -> [String: TomlValue] {
        var root: [String: TomlValue] = [:]
        var currentTablePath: [String] = []

        while !isAtEnd {
            skipWhitespaceAndNewlinesAndComments()
            guard !isAtEnd else { break }

            if current == "[" {
                currentTablePath = try parseTableHeader()
                try ensureTablePath(currentTablePath, in: &root, line: line)
                try expectEndOfLine()
            } else {
                let keyLine = line
                let keyPath = try parseKeyPath()
                skipHorizontalWhitespace()
                guard !isAtEnd, current == "=" else {
                    throw TomlParseError(line: keyLine, message: "expected '=' after key")
                }
                _ = advance()
                skipHorizontalWhitespace()
                let value = try parseValue()
                try insert(value, at: currentTablePath + keyPath, into: &root, line: keyLine)
                try expectEndOfLine()
            }
        }
        return root
    }

    private mutating func parseTableHeader() throws -> [String] {
        let startLine = line
        _ = advance() // '['
        skipHorizontalWhitespace()
        if !isAtEnd, current == "[" {
            throw TomlParseError(line: startLine, message: "array-of-tables syntax '[[...]]' is not supported")
        }
        let path = try parseKeyPath()
        skipHorizontalWhitespace()
        guard !isAtEnd, current == "]" else {
            throw TomlParseError(line: startLine, message: "unterminated table header, expected ']'")
        }
        _ = advance()
        return path
    }

    private mutating func parseKeyPath() throws -> [String] {
        var parts: [String] = []
        while true {
            skipHorizontalWhitespace()
            let key = try parseKeySegment()
            parts.append(key)
            skipHorizontalWhitespace()
            if !isAtEnd, current == "." {
                _ = advance()
                continue
            }
            break
        }
        return parts
    }

    private mutating func parseKeySegment() throws -> String {
        guard !isAtEnd else {
            throw TomlParseError(line: line, message: "unexpected end of input while reading key")
        }
        if current == "\"" {
            return try parseBasicString()
        }
        if current == "'" {
            return try parseLiteralString()
        }
        var name = ""
        while !isAtEnd {
            let ch = current
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "-" {
                name.append(advance())
            } else {
                break
            }
        }
        guard !name.isEmpty else {
            throw TomlParseError(line: line, message: "expected key name")
        }
        return name
    }

    private mutating func parseValue() throws -> TomlValue {
        guard !isAtEnd else {
            throw TomlParseError(line: line, message: "expected value")
        }
        switch current {
        case "\"":
            return .string(try parseBasicString())
        case "'":
            return .string(try parseLiteralString())
        case "[":
            return .array(try parseArray())
        case "{":
            return .table(try parseInlineTable())
        default:
            return try parseScalar()
        }
    }

    private mutating func parseBasicString() throws -> String {
        let startLine = line
        _ = advance() // opening '"'
        var out = ""
        while !isAtEnd {
            let ch = advance()
            if ch == "\"" {
                return out
            }
            if ch == "\n" {
                throw TomlParseError(line: startLine, message: "unterminated basic string")
            }
            if ch == "\\" {
                guard !isAtEnd else {
                    throw TomlParseError(line: startLine, message: "unterminated escape sequence")
                }
                let esc = advance()
                switch esc {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "b": out.append("\u{0008}")
                case "f": out.append("\u{000C}")
                case "u":
                    out.append(try parseUnicodeEscape(digits: 4, startLine: startLine))
                case "U":
                    out.append(try parseUnicodeEscape(digits: 8, startLine: startLine))
                default:
                    throw TomlParseError(line: startLine, message: "invalid escape sequence '\\\(esc)'")
                }
            } else {
                out.append(ch)
            }
        }
        throw TomlParseError(line: startLine, message: "unterminated basic string")
    }

    private mutating func parseUnicodeEscape(digits: Int, startLine: Int) throws -> Character {
        var hex = ""
        for _ in 0..<digits {
            guard !isAtEnd else {
                throw TomlParseError(line: startLine, message: "incomplete unicode escape")
            }
            hex.append(advance())
        }
        guard let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) else {
            throw TomlParseError(line: startLine, message: "invalid unicode scalar '\(hex)'")
        }
        return Character(scalar)
    }

    private mutating func parseLiteralString() throws -> String {
        let startLine = line
        _ = advance() // opening '\''
        var out = ""
        while !isAtEnd {
            let ch = advance()
            if ch == "'" {
                return out
            }
            if ch == "\n" {
                throw TomlParseError(line: startLine, message: "unterminated literal string")
            }
            out.append(ch)
        }
        throw TomlParseError(line: startLine, message: "unterminated literal string")
    }

    private mutating func parseArray() throws -> [TomlValue] {
        let startLine = line
        _ = advance() // '['
        var items: [TomlValue] = []

        while true {
            skipWhitespaceAndNewlinesAndComments()
            guard !isAtEnd else {
                throw TomlParseError(line: startLine, message: "unterminated array")
            }
            if current == "]" {
                _ = advance()
                return items
            }
            items.append(try parseValue())
            skipWhitespaceAndNewlinesAndComments()
            guard !isAtEnd else {
                throw TomlParseError(line: startLine, message: "unterminated array")
            }
            if current == "," {
                _ = advance()
                continue
            }
            if current == "]" {
                _ = advance()
                return items
            }
            throw TomlParseError(line: line, message: "expected ',' or ']' in array")
        }
    }

    private mutating func parseInlineTable() throws -> [String: TomlValue] {
        let startLine = line
        _ = advance() // '{'
        var table: [String: TomlValue] = [:]

        skipHorizontalWhitespace()
        if !isAtEnd, current == "}" {
            _ = advance()
            return table
        }

        while true {
            skipHorizontalWhitespace()
            let keyLine = line
            let keyPath = try parseKeyPath()
            skipHorizontalWhitespace()
            guard !isAtEnd, current == "=" else {
                throw TomlParseError(line: keyLine, message: "expected '=' in inline table")
            }
            _ = advance()
            skipHorizontalWhitespace()
            let value = try parseValue()
            try insert(value, at: keyPath, into: &table, line: keyLine)
            skipHorizontalWhitespace()
            guard !isAtEnd else {
                throw TomlParseError(line: startLine, message: "unterminated inline table")
            }
            if current == "," {
                _ = advance()
                continue
            }
            if current == "}" {
                _ = advance()
                return table
            }
            throw TomlParseError(line: line, message: "expected ',' or '}' in inline table")
        }
    }

    private mutating func parseScalar() throws -> TomlValue {
        let startLine = line
        var token = ""
        while !isAtEnd {
            let ch = current
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r"
                || ch == "#" || ch == "," || ch == "]" || ch == "}"
            {
                break
            }
            token.append(advance())
        }
        guard !token.isEmpty else {
            throw TomlParseError(line: startLine, message: "expected scalar value")
        }
        if token == "true" { return .bool(true) }
        if token == "false" { return .bool(false) }

        let cleaned = token.replacingOccurrences(of: "_", with: "")
        if !cleaned.isEmpty, let intVal = Int(cleaned) {
            return .int(intVal)
        }
        if !cleaned.isEmpty,
           (cleaned.contains(".") || cleaned.contains("e") || cleaned.contains("E")),
           let doubleVal = Double(cleaned), doubleVal.isFinite
        {
            return .double(doubleVal)
        }
        throw TomlParseError(line: startLine, message: "invalid value '\(token)'")
    }

    private mutating func skipHorizontalWhitespace() {
        while !isAtEnd, current == " " || current == "\t" || current == "\r" {
            _ = advance()
        }
    }

    private mutating func skipWhitespaceAndNewlinesAndComments() {
        while !isAtEnd {
            let ch = current
            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" {
                _ = advance()
            } else if ch == "#" {
                while !isAtEnd, current != "\n" {
                    _ = advance()
                }
            } else {
                break
            }
        }
    }

    private mutating func expectEndOfLine() throws {
        skipHorizontalWhitespace()
        if isAtEnd { return }
        if current == "#" {
            while !isAtEnd, current != "\n" {
                _ = advance()
            }
        }
        if isAtEnd { return }
        if current == "\n" {
            _ = advance()
            return
        }
        throw TomlParseError(line: line, message: "unexpected trailing token '\(current)'")
    }

    private func ensureTablePath(
        _ path: [String], in root: inout [String: TomlValue], line: Int
    ) throws {
        guard !path.isEmpty else { return }
        try ensureNestedTable(path[...], in: &root, line: line)
    }

    private func ensureNestedTable(
        _ path: ArraySlice<String>, in dict: inout [String: TomlValue], line: Int
    ) throws {
        guard let head = path.first else { return }
        let tail = path.dropFirst()
        if let existing = dict[head] {
            guard case var .table(sub) = existing else {
                throw TomlParseError(line: line, message: "key '\(head)' is already defined as a non-table")
            }
            try ensureNestedTable(tail, in: &sub, line: line)
            dict[head] = .table(sub)
        } else {
            var sub: [String: TomlValue] = [:]
            try ensureNestedTable(tail, in: &sub, line: line)
            dict[head] = .table(sub)
        }
    }

    private func insert(
        _ value: TomlValue, at path: [String], into root: inout [String: TomlValue], line: Int
    ) throws {
        try insertNested(value, at: path[...], into: &root, line: line)
    }

    private func insertNested(
        _ value: TomlValue, at path: ArraySlice<String>, into dict: inout [String: TomlValue], line: Int
    ) throws {
        guard let head = path.first else { return }
        let tail = path.dropFirst()
        if tail.isEmpty {
            dict[head] = value
            return
        }
        var sub: [String: TomlValue]
        if let existing = dict[head] {
            guard case let .table(existingTable) = existing else {
                throw TomlParseError(line: line, message: "cannot nest under non-table key '\(head)'")
            }
            sub = existingTable
        } else {
            sub = [:]
        }
        try insertNested(value, at: tail, into: &sub, line: line)
        dict[head] = .table(sub)
    }
}
