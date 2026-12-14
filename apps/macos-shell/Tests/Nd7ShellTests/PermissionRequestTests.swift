import Foundation
import Testing

import Nd7CoreModel

struct PermissionRequestTests {
    private let created = Date(timeIntervalSince1970: 1_800_000_000)

    private func request(reason: String, deadline: Date? = nil) -> PermissionRequest {
        PermissionRequest(
            blockID: BlockID(),
            sessionID: SessionID(),
            kind: .writeAccess(path: "/Users/tester/data"),
            canonicalTarget: "/Users/tester/data",
            requestedScope: .once,
            reason: reason,
            createdAt: created,
            deadline: deadline
        )
    }

    @Test func stripsControlCharactersFromTheReason() {
        #expect(sanitizedPermissionReason("write\u{0007}the\nfile") == "write the file")
        #expect(sanitizedPermissionReason("\u{001B}[31mred\u{001B}[0m") == "[31mred [0m")
    }

    @Test func collapsesAndTrimsWhitespace() {
        #expect(sanitizedPermissionReason("  needs   the\t\tcache  ") == "needs the cache")
        #expect(sanitizedPermissionReason("\n\n") == "")
    }

    @Test func capsTheReasonAt512Bytes() {
        let long = String(repeating: "a", count: 600)

        let capped = sanitizedPermissionReason(long)

        #expect(capped.count == 512)
        #expect(capped.utf8.count == 512)
    }

    @Test func capsOnACharacterBoundary() {
        let emoji = String(repeating: "🙂", count: 200)

        let capped = sanitizedPermissionReason(emoji)

        #expect(capped.utf8.count == 512)
        #expect(capped.count == 128)
        #expect(capped.allSatisfy { $0 == "🙂" })
    }

    @Test func capsAReasonThatCannotFillTheLastBytes() {
        // 510 bytes of ASCII, then a character that will not fit in two.
        let reason = String(repeating: "a", count: 510) + "🙂"

        let capped = sanitizedPermissionReason(reason)

        #expect(capped.utf8.count == 510)
        #expect(capped.count == 510)
    }

    @Test func sanitizesTheReasonItIsBuiltWith() {
        #expect(request(reason: "needs\nthe cache").reason == "needs the cache")
    }

    @Test func waitsFourHoursByDefault() {
        #expect(request(reason: "x").deadline == created.addingTimeInterval(4 * 60 * 60))
        #expect(request(reason: "x").status == .pending)
    }

    @Test func takesAGivenDeadline() {
        let soon = created.addingTimeInterval(30)

        #expect(request(reason: "x", deadline: soon).deadline == soon)
    }
}
