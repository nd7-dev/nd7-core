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
        // Idle zsh prompt uses directory name and sets isAtShellPrompt = true.
        let zsh = BlockProcessInfo(pid: 100, name: "zsh", argv0: "-zsh", cwd: "/Users/me/code/nd7-core")
        let idle = BlockProcessInfo.classify(foreground: zsh, homeDirectory: "/Users/me")
        #expect(idle.kind == .shell)
        #expect(idle.displayName == "nd7-core")
        #expect(idle.isAtShellPrompt)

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
        #expect(backAtShell.kind == .shell)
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
}
