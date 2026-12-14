import Foundation
import Testing

import Nd7CoreModel

struct IdentifierTests {
    /// The shape F1 requires of every structural id.
    private let structuralPattern = /^(session|window|block|split):[0-9a-f-]{36}$/

    @Test func structuralIDsMatchTheSpecShape() {
        #expect(SessionID().rawValue.wholeMatch(of: structuralPattern) != nil)
        #expect(WindowID().rawValue.wholeMatch(of: structuralPattern) != nil)
        #expect(BlockID().rawValue.wholeMatch(of: structuralPattern) != nil)
        #expect(SplitID().rawValue.wholeMatch(of: structuralPattern) != nil)
    }

    @Test func everyIDCarriesItsOwnPrefix() {
        #expect(SessionID().rawValue.hasPrefix("session:"))
        #expect(WindowID().rawValue.hasPrefix("window:"))
        #expect(BlockID().rawValue.hasPrefix("block:"))
        #expect(SplitID().rawValue.hasPrefix("split:"))
        #expect(RequestID().rawValue.hasPrefix("request:"))
        #expect(GrantID().rawValue.hasPrefix("grant:"))
    }

    @Test func freshIDsAreAllDifferent() {
        let ids = Set((0..<1000).map { _ in BlockID() })
        #expect(ids.count == 1000)
    }

    @Test func uuidsCarryTheVersionAndVariantBits() {
        let uuid = UUIDv7.string()
        let fields = uuid.split(separator: "-")

        #expect(fields.count == 5)
        #expect(fields[2].hasPrefix("7"))
        #expect("89ab".contains(fields[3].first!))
    }

    @Test func uuidsSortByTheTimeTheyWereMade() {
        let times = [1_000_000.0, 1_000_000.5, 1_000_001.0, 2_000_000.0]
        let uuids = times.map { UUIDv7.string(now: Date(timeIntervalSince1970: $0)) }

        #expect(uuids == uuids.sorted())
    }
}
