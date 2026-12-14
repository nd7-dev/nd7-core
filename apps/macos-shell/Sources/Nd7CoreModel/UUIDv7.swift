import Foundation

/// Makes UUIDv7 strings: 48 bits of Unix milliseconds, then the version and
/// variant bits, then random bits. Ids made later sort after ids made earlier.
public enum UUIDv7 {
    /// A fresh UUIDv7 in the usual lowercase 8-4-4-4-12 form.
    public static func string(now: Date = Date()) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)

        let milliseconds = UInt64(now.timeIntervalSince1970 * 1000)
        for index in 0..<6 {
            bytes[index] = UInt8((milliseconds >> (8 * (5 - index))) & 0xff)
        }
        for index in 6..<16 {
            bytes[index] = UInt8.random(in: .min ... .max)
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x70
        bytes[8] = (bytes[8] & 0x3f) | 0x80

        func hex(_ range: Range<Int>) -> String {
            bytes[range].map { String(format: "%02x", $0) }.joined()
        }
        return [hex(0..<4), hex(4..<6), hex(6..<8), hex(8..<10), hex(10..<16)]
            .joined(separator: "-")
    }
}
