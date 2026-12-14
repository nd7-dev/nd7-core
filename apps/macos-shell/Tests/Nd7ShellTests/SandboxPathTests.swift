import Foundation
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

    @Test func refusesThePathsThatHoldAFloorPath() {
        #expect(isFloor("/"))
        #expect(isFloor("~"))
        #expect(isFloor("~/.codex"))
        #expect(isFloor("~/.local"))
        #expect(isFloor("~/.local/state"))
    }

    @Test func refusesAFloorPathWrittenInAnotherCase() {
        #expect(isFloor("~/.ND7/x"))
        #expect(isFloor("~/.Claude/Settings.json"))
        #expect(isFloor("~/.CODEX"))
    }

    @Test func refusesAPathThatIsStillRelative() {
        #expect(isFloor("data/logs"))
        #expect(isFloor("../x"))
        #expect(isFloor("~other/foo"))
    }

    @Test func refusesASymlinkThatLeadsToAFloorPath() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "nd7-floor-\(UUID().uuidString)")
        let fakeHome = root.appending(path: "home")
        try files.createDirectory(
            at: fakeHome.appending(path: ".nd7"), withIntermediateDirectories: true
        )
        defer { try? files.removeItem(at: root) }
        try files.createSymbolicLink(
            at: root.appending(path: "link"), withDestinationURL: fakeHome.appending(path: ".nd7")
        )

        #expect(isImmutableFloorPath(
            root.appending(path: "link/x").path, homeDirectory: fakeHome.path
        ))
        #expect(!isImmutableFloorPath(
            root.appending(path: "project/src").path, homeDirectory: fakeHome.path
        ))
    }
}
