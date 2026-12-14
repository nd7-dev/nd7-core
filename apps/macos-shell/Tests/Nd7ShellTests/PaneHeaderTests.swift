import Testing

import Nd7Shell

struct PaneHeaderTests {
    private let home = "/Users/ahmed"

    @Test func turnsTheHomeDirectoryIntoATilde() {
        #expect(abbreviateHomePath("/Users/ahmed", home: home) == "~")
        #expect(abbreviateHomePath("/Users/ahmed/code/nd7", home: home) == "~/code/nd7")
        #expect(abbreviateHomePath("/Users/ahmed/code", home: "/Users/ahmed/") == "~/code")
    }

    @Test func leavesPathsOutsideHomeAlone() {
        #expect(abbreviateHomePath("/Users/ahmed2/code", home: home) == "/Users/ahmed2/code")
        #expect(abbreviateHomePath("/tmp/work", home: home) == "/tmp/work")
        #expect(abbreviateHomePath("", home: home) == "")
    }

    @Test func describesBothSandboxStates() {
        let sandboxed = sandboxBadge(sandboxed: true)
        #expect(sandboxed.title == "allow-all (sandboxed)")
        #expect(!sandboxed.isWarning)

        let unsandboxed = sandboxBadge(sandboxed: false)
        #expect(unsandboxed.title == "unsandboxed (--no-sandbox)")
        #expect(unsandboxed.isWarning)
    }

    @Test func formatsExitedStatusOnlyWhenExited() {
        #expect(exitedBadgeTitle(for: .idle) == nil)
        #expect(exitedBadgeTitle(for: .busy) == nil)
        #expect(exitedBadgeTitle(for: .exited(code: 7)) == "exited (7)")
    }
}
