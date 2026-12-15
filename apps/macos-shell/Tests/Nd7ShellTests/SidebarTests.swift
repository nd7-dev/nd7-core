import SwiftUI
import Testing

import Nd7CoreModel
import Nd7Shell

/// The pure parts of the sidebar: the icon a program gets and the name a new
/// session gets.
struct SidebarTests {
    @Test func givesEveryProgramItsOwnIconAndTint() {
        let programs: [ProgramKind] = [.shell, .claude, .codex, .antigravity, .gemini]
        let icons = programs.map { sidebarIcon(for: $0) }

        #expect(Set(icons.map(\.symbol)).count == programs.count)
        #expect(Set(icons.map(\.tint)).count == programs.count)
        #expect(icons.allSatisfy { !$0.symbol.isEmpty })
    }

    @Test func namesTheFirstSessionOne() {
        #expect(MainWindowController.nextSessionLabel(taken: []) == "Session 1")
    }

    @Test func skipsTheNumbersAlreadyTaken() {
        let taken = ["Session 1", "play-store-seo", "Session 2"]
        #expect(MainWindowController.nextSessionLabel(taken: taken) == "Session 3")
    }

    @Test func fillsAGapRatherThanCountingOn() {
        #expect(MainWindowController.nextSessionLabel(taken: ["Session 2"]) == "Session 1")
    }

    @Test func classifiesForegroundProcessesAndPreservesAgentAcrossChildTools() {
        // Idle zsh/bash/fish prompts get shell-specific ProgramKinds and directory labels.
        let zsh = BlockProcessInfo(pid: 100, name: "zsh", argv0: "-zsh", cwd: "/Users/me/code/nd7-core")
        let idle = BlockProcessInfo.classify(foreground: zsh, homeDirectory: "/Users/me")
        #expect(idle.kind == .zsh)
        #expect(idle.kind.isShell)
        #expect(idle.displayName == "nd7-core")
        #expect(idle.isAtShellPrompt)

        let bash = BlockProcessInfo(pid: 101, name: "bash", argv0: "-bash", cwd: "/Users/me")
        let bashIdle = BlockProcessInfo.classify(foreground: bash, homeDirectory: "/Users/me")
        #expect(bashIdle.kind == .bash)
        #expect(bashIdle.kind.isShell)
        #expect(bashIdle.displayName == "~")
        #expect(bashIdle.isAtShellPrompt)

        let fish = BlockProcessInfo(pid: 102, name: "fish", argv0: "fish", cwd: "/Users/me/app")
        let fishIdle = BlockProcessInfo.classify(foreground: fish, homeDirectory: "/Users/me")
        #expect(fishIdle.kind == .fish)
        #expect(fishIdle.kind.isShell)
        #expect(fishIdle.displayName == "app")
        #expect(fishIdle.isAtShellPrompt)

        // Node running claude script is classified as Claude Code.
        let claude = BlockProcessInfo(
            pid: 200, name: "node", script: "/opt/homebrew/bin/claude", cwd: "/Users/me/code/nd7"
        )
        let c = BlockProcessInfo.classify(foreground: claude)
        #expect(c.kind == .claude)
        #expect(c.displayName == "Claude Code")
        #expect(!c.isAtShellPrompt)

        // Child git/zsh spawned by Antigravity keeps Antigravity badge via ancestors.
        let childGit = BlockProcessInfo(pid: 301, name: "git", argv0: "git")
        let agyParent = BlockProcessInfo(pid: 300, name: "agy", argv0: "agy")
        let nested = BlockProcessInfo.classify(foreground: childGit, ancestors: [agyParent])
        #expect(nested.kind == .antigravity)
        #expect(nested.displayName == "Antigravity")
        #expect(!nested.isAtShellPrompt)

        // Standalone Neovim / Cargo / SSH / Docker.
        #expect(BlockProcessInfo.classify(foreground: BlockProcessInfo(pid: 400, name: "nvim")).kind == .neovim)
        #expect(BlockProcessInfo.classify(foreground: BlockProcessInfo(pid: 401, name: "cargo")).kind == .rust)
        #expect(BlockProcessInfo.classify(foreground: BlockProcessInfo(pid: 402, name: "ssh")).kind == .ssh)
        #expect(BlockProcessInfo.classify(foreground: BlockProcessInfo(pid: 403, name: "docker")).kind == .docker)

        // Exiting Claude back to zsh clears the Claude badge even if stale
        // `agentName == "claude"` remains on the server block.
        let backAtShell = BlockProcessInfo.classify(
            foreground: zsh,
            ancestors: [],
            agentName: "claude",
            homeDirectory: "/Users/me"
        )
        #expect(backAtShell.kind == .zsh)
        #expect(backAtShell.displayName == "nd7-core")
        #expect(backAtShell.isAtShellPrompt)
    }

    @Test func everyProgramKindHasValidNerdGlyphAndTint() {
        for kind in ProgramKind.allCases {
            let badge = sidebarBadge(for: kind)
            #expect(!badge.nerdGlyph.isEmpty)
            #expect(!badge.sfSymbol.isEmpty)
        }
    }

    @MainActor
    @Test func everyProgramKindRendersVectorIconInDarkAndLightModes() {
        for kind in ProgramKind.allCases {
            for darkMode in [true, false] {
                let image = ProgramIconRenderer.image(for: kind, size: 18, darkMode: darkMode)
                #expect(image.size == NSSize(width: 18, height: 18))
                #expect(!image.isTemplate)
                #expect(!image.representations.isEmpty)
            }
        }
    }

    @Test func computesSessionReorderIndicesWithoutOffByOne() {
        let a = SessionID()
        let b = SessionID()
        let c = SessionID()
        let order = [a, b, c]

        // No-op drops return nil.
        #expect(SidebarDragMath.sessionTargetIndex(moving: a, relativeTo: a, edge: .top, in: order) == nil)
        #expect(SidebarDragMath.sessionTargetIndex(moving: a, relativeTo: b, edge: .top, in: order) == nil)
        #expect(SidebarDragMath.sessionTargetIndex(moving: c, relativeTo: b, edge: .bottom, in: order) == nil)

        // Moving downward adjusts for removal of source index.
        #expect(SidebarDragMath.sessionTargetIndex(moving: a, relativeTo: b, edge: .bottom, in: order) == 1)
        #expect(SidebarDragMath.sessionTargetIndex(moving: a, relativeTo: c, edge: .bottom, in: order) == 2)

        // Moving upward lands cleanly before/after target.
        #expect(SidebarDragMath.sessionTargetIndex(moving: c, relativeTo: a, edge: .top, in: order) == 0)
        #expect(SidebarDragMath.sessionTargetIndex(moving: c, relativeTo: a, edge: .bottom, in: order) == 1)
    }

    @Test func computesSameSessionAndCrossSessionWindowMoves() {
        func makeWindow(_ label: String) -> Nd7CoreModel.Window {
            let b = Block(label: label, workingDirectory: "/tmp")
            return Nd7CoreModel.Window(label: label, layout: .leaf(b.id), blocks: [b.id: b], focusedBlock: b.id)
        }

        let w1 = makeWindow("W1")
        let w2 = makeWindow("W2")
        let w3 = makeWindow("W3")
        let w4 = makeWindow("W4")
        let s1 = Session(label: "S1", windows: [w1, w2, w3])
        let s2 = Session(label: "S2", windows: [w4])
        let sessions = [s1, s2]

        // Same-session no-ops.
        #expect(
            SidebarDragMath.windowMoveTarget(
                moving: w1.id,
                drop: .windowEdge(sessionID: s1.id, windowID: w2.id, edge: .top),
                in: sessions
            ) == nil
        )
        #expect(
            SidebarDragMath.windowMoveTarget(
                moving: w1.id,
                drop: .sessionContainer(sessionID: s1.id),
                in: sessions
            ) == nil
        )

        // Same-session move downward and upward.
        #expect(
            SidebarDragMath.windowMoveTarget(
                moving: w1.id,
                drop: .windowEdge(sessionID: s1.id, windowID: w2.id, edge: .bottom),
                in: sessions
            ) == WindowMoveDestination(targetSession: s1.id, index: 1)
        )
        #expect(
            SidebarDragMath.windowMoveTarget(
                moving: w3.id,
                drop: .sessionContainer(sessionID: s1.id),
                in: sessions
            ) == WindowMoveDestination(targetSession: s1.id, index: 0)
        )

        // Cross-session drop onto expanded header inserts at 0; folded header appends at end.
        #expect(
            SidebarDragMath.windowMoveTarget(
                moving: w2.id,
                drop: .sessionContainer(sessionID: s2.id),
                in: sessions,
                isTargetSessionFolded: false
            ) == WindowMoveDestination(targetSession: s2.id, index: 0)
        )
        #expect(
            SidebarDragMath.windowMoveTarget(
                moving: w2.id,
                drop: .sessionContainer(sessionID: s2.id),
                in: sessions,
                isTargetSessionFolded: true
            ) == WindowMoveDestination(targetSession: s2.id, index: 1)
        )
        // Cross-session drop after w4 appends at index 1.
        #expect(
            SidebarDragMath.windowMoveTarget(
                moving: w2.id,
                drop: .windowEdge(sessionID: s2.id, windowID: w4.id, edge: .bottom),
                in: sessions
            ) == WindowMoveDestination(targetSession: s2.id, index: 1)
        )

        // Live draft mutation keeps an emptied source session visible until drop.
        var draft = sessions
        #expect(SidebarDragMath.moveWindowInDraft(w4.id, toSession: s1.id, atIndex: 0, in: &draft))
        #expect(draft.count == 2)
        #expect(draft[0].windows.map(\.id) == [w4.id, w1.id, w2.id, w3.id])
        #expect(draft[1].windows.isEmpty)
        // Dragging back to the emptied session restores it cleanly before drop.
        #expect(SidebarDragMath.moveWindowInDraft(w4.id, toSession: s2.id, atIndex: 0, in: &draft))
        #expect(draft[1].windows.map(\.id) == [w4.id])

        // Live session draft reorder.
        #expect(SidebarDragMath.moveSessionInDraft(s2.id, toIndex: 0, in: &draft))
        #expect(draft.map(\.id) == [s2.id, s1.id])
    }
}
