import Testing

import Nd7CoreModel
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
        #expect(sandboxed.title == "sandboxed")
        #expect(!sandboxed.isWarning)

        let unsandboxed = sandboxBadge(sandboxed: false)
        #expect(unsandboxed.title == "unsandboxed")
        #expect(!unsandboxed.isWarning)
    }

    @Test func describesLiveProcessAndBadgeModes() {
        let paneSandboxed = SandboxState(sandboxed: true, projectRoot: "/tmp", processSandboxed: false)
        let procSandboxed = SandboxState(sandboxed: false, projectRoot: "/tmp", processSandboxed: true)
        let unconfined = SandboxState(sandboxed: false, projectRoot: "/tmp", processSandboxed: false)

        #expect(sandboxBadge(sandbox: paneSandboxed, badgeMode: .sandboxedOnly)?.title == "sandboxed")
        #expect(sandboxBadge(sandbox: procSandboxed, badgeMode: .sandboxedOnly)?.title == "sandboxed (process)")
        #expect(sandboxBadge(sandbox: unconfined, badgeMode: .sandboxedOnly) == nil)
        #expect(sandboxBadge(sandbox: unconfined, badgeMode: .always)?.title == "unsandboxed")
        #expect(sandboxBadge(sandbox: paneSandboxed, badgeMode: .never) == nil)
        #expect(sandboxBadge(sandbox: procSandboxed, badgeMode: .never) == nil)
    }

    @Test func formatsExitedStatusOnlyWhenExited() {
        #expect(exitedBadgeTitle(for: .idle) == nil)
        #expect(exitedBadgeTitle(for: .busy) == nil)
        #expect(exitedBadgeTitle(for: .exited(code: 7)) == "exited (7)")
    }

    @MainActor
    @Test func hidesZoomButtonOnSinglePaneWindows() {
        let header = PaneHeaderView()
        let block = Block(id: BlockID(), label: "zsh", workingDirectory: "/tmp", program: .shell)

        header.configure(block: block, isSandboxed: false, isZoomed: false, canZoom: false)
        #expect(!header.isZoomButtonVisible)

        header.configure(block: block, isSandboxed: false, isZoomed: false, canZoom: true)
        #expect(header.isZoomButtonVisible)

        // If somehow zoomed, keep the unzoom button visible so the user can always unzoom.
        header.configure(block: block, isSandboxed: false, isZoomed: true, canZoom: false)
        #expect(header.isZoomButtonVisible)
    }
}
