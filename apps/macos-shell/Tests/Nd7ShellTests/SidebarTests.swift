import SwiftUI
import Testing

import Nd7CoreModel
@testable import Nd7Shell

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

    @Test func scopesSessionNumberingPerHostSoRemoteSessionOneDoesNotSkipLocalSessionOne() {
        let remoteSession = Session(
            label: "Session 1",
            windows: [],
            host: "jupiter"
        )
        #expect(MainWindowController.nextSessionLabel(in: [remoteSession], host: nil) == "Session 1")
        #expect(MainWindowController.nextSessionLabel(in: [remoteSession], host: "jupiter") == "Session 2")
        #expect(MainWindowController.nextSessionLabel(in: [remoteSession], host: "khufu") == "Session 1")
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

    @Test func classifyAvoidsPathSubstringFalsePositivesAndMarksShellScriptsBusy() {
        // Parent directory names containing agent names must NOT trigger agent badges.
        let pyInGeminiDir = BlockProcessInfo(
            pid: 500, name: "python3", script: "/Users/me/gemini/train.py", cwd: "/Users/me/gemini"
        )
        let pyRes = BlockProcessInfo.classify(foreground: pyInGeminiDir)
        #expect(pyRes.kind != .gemini)
        #expect(pyRes.displayName == "train.py")

        let nodeInClaudeDir = BlockProcessInfo(
            pid: 501, name: "node", script: "/Users/me/claude-notes/server.js", cwd: "/Users/me/claude-notes"
        )
        let nodeRes = BlockProcessInfo.classify(foreground: nodeInClaudeDir)
        #expect(nodeRes.kind != .claude)
        #expect(nodeRes.displayName == "server.js")

        // Executable basename wins over a parent directory named after another agent.
        let codexUnderClaudeUser = BlockProcessInfo(
            pid: 502, name: "codex", path: "/Users/claude/bin/codex"
        )
        let codexRes = BlockProcessInfo.classify(foreground: codexUnderClaudeUser)
        #expect(codexRes.kind == .codex)
        #expect(codexRes.displayName == "Codex")

        // Real package install paths still classify properly even when script basename is cli.js.
        let claudePkg = BlockProcessInfo(
            pid: 503,
            name: "node",
            script: "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"
        )
        #expect(BlockProcessInfo.classify(foreground: claudePkg).kind == .claude)

        let claudeNative = BlockProcessInfo(
            pid: 504,
            name: "2.1.114",
            path: "/Users/me/.local/share/claude/versions/2.1.114"
        )
        #expect(BlockProcessInfo.classify(foreground: claudeNative).kind == .claude)

        // Running a shell script (`bash deploy.sh`) is NOT an idle shell prompt.
        let bashScript = BlockProcessInfo(
            pid: 505,
            name: "bash",
            script: "/Users/me/proj/deploy.sh",
            cwd: "/Users/me/proj"
        )
        let scriptRes = BlockProcessInfo.classify(foreground: bashScript, homeDirectory: "/Users/me")
        #expect(scriptRes.kind == .bash)
        #expect(scriptRes.displayName == "deploy.sh")
        #expect(!scriptRes.isAtShellPrompt)

        // Fallback argv with shell-wrapped agent still detects the agent, while
        // a script inside a directory named after an agent does not.
        let wrappedAgent = BlockProcessInfo.classify(
            foreground: nil,
            fallbackArgv: ["/bin/zsh", "-lc", "exec \"$@\"", "--", "claude"]
        )
        #expect(wrappedAgent.kind == .claude)

        let fallbackScript = BlockProcessInfo.classify(
            foreground: nil,
            fallbackArgv: ["python3", "/Users/me/codex/run.py"]
        )
        #expect(fallbackScript.kind != .codex)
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

    @MainActor
    @Test func draggedWindowCrossesConsecutiveFoldedSessionsUpwardAndDownward() {
        func makeWindow(_ label: String) -> Nd7CoreModel.Window {
            let b = Block(label: label, workingDirectory: "/tmp")
            return Nd7CoreModel.Window(label: label, layout: .leaf(b.id), blocks: [b.id: b], focusedBlock: b.id)
        }

        let wA = makeWindow("WA")
        let wB = makeWindow("WB")
        let wC = makeWindow("WC")
        let wD = makeWindow("WD")
        let sA = Session(label: "A", windows: [wA])
        let sB = Session(label: "B", windows: [wB])
        let sC = Session(label: "C", windows: [wC])
        let sD = Session(label: "D", windows: [wD])
        let folded: Set<SessionID> = [sB.id, sC.id]

        let controller = SidebarLiveDragController()
        controller.activeItem = .window(wD.id)
        controller.draftSessions = [sA, sB, sC, sD]
        controller.rowFrames = [
            "session:\(sA.id.rawValue)": CGRect(x: 6, y: 10, width: 200, height: 24),
            "window:\(wA.id.rawValue)": CGRect(x: 6, y: 36, width: 200, height: 30),
            "session:\(sB.id.rawValue)": CGRect(x: 6, y: 68, width: 200, height: 24),
            "session:\(sC.id.rawValue)": CGRect(x: 6, y: 94, width: 200, height: 24),
            "session:\(sD.id.rawValue)": CGRect(x: 6, y: 120, width: 200, height: 24),
            "window:\(wD.id.rawValue)": CGRect(x: 6, y: 146, width: 200, height: 30),
        ]

        // Dragging wD upward past both folded headers (B and C) appends into A.
        controller.updateWindowReorder(
            windowID: wD.id,
            cardMidY: 60, // above sB.minY - 2 (66)
            isSessionFolded: { folded.contains($0) },
            unfoldSession: { _ in },
            animation: nil
        )
        #expect(controller.draftSessions?[0].windows.map(\.id) == [wA.id, wD.id])
        #expect(controller.draftSessions?[3].windows.isEmpty == true)

        // Symmetrically dragging wD downward from A past both folded headers (B and C) prepends into D.
        controller.rowFrames["window:\(wD.id.rawValue)"] = CGRect(x: 6, y: 68, width: 200, height: 30)
        controller.rowFrames["session:\(sB.id.rawValue)"] = CGRect(x: 6, y: 100, width: 200, height: 24)
        controller.rowFrames["session:\(sC.id.rawValue)"] = CGRect(x: 6, y: 126, width: 200, height: 24)
        controller.rowFrames["session:\(sD.id.rawValue)"] = CGRect(x: 6, y: 152, width: 200, height: 24)
        controller.updateWindowReorder(
            windowID: wD.id,
            cardMidY: 160, // below sC.maxY + 2 (152)
            isSessionFolded: { folded.contains($0) },
            unfoldSession: { _ in },
            animation: nil
        )
        #expect(controller.draftSessions?[0].windows.map(\.id) == [wA.id])
        #expect(controller.draftSessions?[3].windows.map(\.id) == [wD.id])
        controller.resetImmediately()
    }

    @MainActor
    @Test func quickDropOntoFoldedSessionUpdatesDraftAndSettlesNearTargetHeader() {
        func makeWindow(_ label: String) -> Nd7CoreModel.Window {
            let b = Block(label: label, workingDirectory: "/tmp")
            return Nd7CoreModel.Window(label: label, layout: .leaf(b.id), blocks: [b.id: b], focusedBlock: b.id)
        }

        let w1 = makeWindow("W1")
        let w2 = makeWindow("W2")
        let s1 = Session(label: "Source", windows: [w1])
        let s2 = Session(label: "Folded", windows: [w2])

        let controller = SidebarLiveDragController()
        controller.containerHeight = 600
        controller.activeItem = .window(w1.id)
        controller.draftSessions = [s1, s2]
        controller.hoveredFoldedSession = s2.id
        controller.liftedPreview = LiftedDragPreviewModel(
            payload: .window(w1.id),
            label: "W1",
            program: .shell,
            windowCount: 0,
            isSelected: false,
            width: 200,
            height: 30
        )
        // Source slot is far above (y=36) while folded target header is down at y=200.
        controller.rowFrames = [
            "session:\(s1.id.rawValue)": CGRect(x: 6, y: 10, width: 200, height: 24),
            "window:\(w1.id.rawValue)": CGRect(x: 6, y: 36, width: 200, height: 30),
            "session:\(s2.id.rawValue)": CGRect(x: 6, y: 200, width: 200, height: 24),
        ]

        var unfolded: [SessionID] = []
        var committed: (WindowID, SessionID, Int?)?
        controller.endDrag(
            isSessionFolded: { $0 == s2.id },
            unfoldSession: { unfolded.append($0) },
            commitSessionMove: { _, _ in },
            commitWindowMove: { wid, sid, idx in committed = (wid, sid, idx) },
            animation: nil
        )

        #expect(unfolded == [s2.id])
        #expect(committed?.0 == w1.id)
        #expect(committed?.1 == s2.id)
        #expect(committed?.2 == 1)
        // Draft was updated immediately before settling so the window doesn't snap back to source.
        #expect(controller.draftSessions?[0].windows.isEmpty == true)
        #expect(controller.draftSessions?[1].windows.map(\.id) == [w2.id, w1.id])
        // Settle target is below folded target header (y > 224), NOT back at stale source y=51.
        #expect(controller.liftedCenterY > 224)
        controller.resetImmediately()
    }

    @MainActor
    @Test func authoritativeSessionRestoresFullWindowsFromFilteredCopy() {
        let exitedBlock = Block(label: "old", workingDirectory: "/tmp", activity: .exited(code: 0))
        let exitedWin = Nd7CoreModel.Window(
            label: "match-exited",
            layout: .leaf(exitedBlock.id),
            blocks: [exitedBlock.id: exitedBlock],
            focusedBlock: exitedBlock.id
        )
        let busyBlock = Block(label: "server", workingDirectory: "/tmp", activity: .busy)
        let busyWin = Nd7CoreModel.Window(
            label: "hidden-server",
            layout: .leaf(busyBlock.id),
            blocks: [busyBlock.id: busyBlock],
            focusedBlock: busyBlock.id
        )
        let fullSession = Session(label: "Work", windows: [exitedWin, busyWin])

        let filtered = SidebarView.filterSessions([fullSession], query: "match-exited")
        #expect(filtered.count == 1)
        #expect(filtered[0].windows.count == 1)
        // Truncated copy alone would falsely skip close confirmation!
        #expect(!MainWindowController.sessionNeedsCloseConfirmation(filtered[0]))

        let resolved = SidebarView.authoritativeSession(for: filtered[0], in: [fullSession])
        #expect(resolved.windows.count == 2)
        #expect(MainWindowController.sessionNeedsCloseConfirmation(resolved))
    }

    @MainActor
    @Test func localHostFoldStateRequiresRemoteHostsAndEmptyFilter() {
        #expect(!SidebarView.isLocalHostFolded(hasAnyRemoteHosts: false, activeFilter: "", persistedLocalFolded: true))
        #expect(!SidebarView.isLocalHostFolded(hasAnyRemoteHosts: true, activeFilter: "abc", persistedLocalFolded: true))
        #expect(!SidebarView.isLocalHostFolded(hasAnyRemoteHosts: true, activeFilter: "", persistedLocalFolded: false))
        #expect(SidebarView.isLocalHostFolded(hasAnyRemoteHosts: true, activeFilter: "", persistedLocalFolded: true))
    }

    @MainActor
    @Test func filterSessionsMatchesRemoteHostSSHTarget() {
        let b = Block(label: "zsh", workingDirectory: "/srv/app")
        let win = Nd7CoreModel.Window(label: "api", layout: .leaf(b.id), blocks: [b.id: b], focusedBlock: b.id)
        let remoteSession = Session(label: "Main", windows: [win], host: "prod")

        // Without extraHostTokens, filtering by sshTarget IP would return empty.
        #expect(SidebarView.filterSessions([remoteSession], query: "10.0.1.42").isEmpty)
        // With host.sshTarget passed, active sessions stay visible instead of showing RemoteHostEmptyRow.
        let matched = SidebarView.filterSessions([remoteSession], query: "10.0.1.42", extraHostTokens: "deploy@10.0.1.42")
        #expect(matched.map(\.id) == [remoteSession.id])
        #expect(matched[0].windows.map(\.id) == [win.id])
    }

    @MainActor
    @Test func renamingWindowFromInboxUnfoldsHostAndSessionAndClearsFilter() {
        let suite = "aim.sidebar.inbox.rename.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-sidebar-\(UUID().uuidString)/config.toml")
        let settings = AppSettings(defaults: defaults, configURL: missing)

        let b = Block(label: "zsh", workingDirectory: "/srv")
        let win = Nd7CoreModel.Window(label: "worker", layout: .leaf(b.id), blocks: [b.id: b], focusedBlock: b.id)
        let remoteSession = Session(label: "Jobs", windows: [win], host: "gpu-1")

        settings.setHostFolded("gpu-1", folded: true)
        settings.setSessionFolded(remoteSession.id, folded: true)

        let uiState = SidebarUIState()
        uiState.mode = .activity
        uiState.isFilterVisible = true
        uiState.filterText = "Jobs worker"

        let editing = RailEditingState()

        SidebarView.beginRenamingWindowFromInbox(
            windowID: win.id,
            sessions: [remoteSession],
            settings: settings,
            uiState: uiState,
            editing: editing
        )

        #expect(!settings.isHostFolded("gpu-1"))
        #expect(!settings.isSessionFolded(remoteSession.id))
        #expect(!uiState.isFilterVisible)
        #expect(uiState.filterText.isEmpty)
        #expect(uiState.mode == .sessions)
        #expect(editing.target == .window(win.id))
        #expect(editing.draft == "worker")
    }
}
