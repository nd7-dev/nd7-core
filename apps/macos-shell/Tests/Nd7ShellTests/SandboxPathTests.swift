import Testing

import Nd7CoreModel

struct SandboxPathTests {
    private let home = "/Users/tester"

    private func canonical(_ path: String) -> String {
        canonicalPath(path, homeDirectory: home)
    }

    private func isFloor(_ path: String) -> Bool {
        isImmutableFloorPath(path, homeDirectory: home)
    }

    @Test func expandsTheHomeDirectory() {
        #expect(canonical("~") == home)
        #expect(canonical("~/data") == "/Users/tester/data")
    }

    @Test func worksOutDotsAndSpareSlashes() {
        #expect(canonical("/a/./b//c/") == "/a/b/c")
        #expect(canonical("/a/b/../c") == "/a/c")
        #expect(canonical("~/foo/../.nd7/x") == "/Users/tester/.nd7/x")
    }

    @Test func neverClimbsAboveTheRoot() {
        #expect(canonical("/a/../../..") == "/")
        #expect(canonical("/") == "/")
    }

    @Test func leavesOtherPathsAsTheyAre() {
        #expect(canonical("data/../logs") == "logs")
        #expect(canonical("../logs") == "../logs")
        #expect(canonical("~other/foo") == "~other/foo")
    }

    @Test func refusesTheSandboxState() {
        #expect(isFloor("~/.nd7"))
        #expect(isFloor("~/.nd7/sessions/4812/record.json"))
        #expect(isFloor("~/foo/../.nd7/run/nd7d.sock"))
        #expect(isFloor("/Users/tester/.local/state/nd7"))
        #expect(isFloor("~/.local/state/nd7/sessions/x/events.ndjson"))
    }

    @Test func refusesTheAgentConfigFiles() {
        #expect(isFloor("~/.claude/settings.json"))
        #expect(isFloor("~/.codex/config.toml"))
        #expect(isFloor("~/.codex/hooks.json"))
    }

    @Test func allowsEverythingElse() {
        #expect(!isFloor("~/data"))
        #expect(!isFloor("~/.claude/projects/notes.md"))
        #expect(!isFloor("~/.codex/other.toml"))
        #expect(!isFloor("/Users/other/.nd7/x"))
    }

    @Test func matchesOnlyWholePathSegments() {
        #expect(!isFloor("~/.nd7-backup"))
        #expect(!isFloor("~/.local/state/nd7x/log"))
    }
}
