import Foundation
import Testing

import Nd7CoreModel
@testable import Nd7Shell

@Suite @MainActor struct UIPolishTests {
    @Test func parsesUnifiedCommandPalettePrefixes() {
        #expect(CommandPaletteMode.parse("") == .windows(query: ""))
        #expect(CommandPaletteMode.parse("claude") == .windows(query: "claude"))
        #expect(CommandPaletteMode.parse(">") == .commands(query: ""))
        #expect(CommandPaletteMode.parse("> split right") == .commands(query: "split right"))
        #expect(CommandPaletteMode.parse("  + claudep") == .launchers(query: "claudep"))
        #expect(CommandPaletteMode.parse("# tokyo") == .themes(query: "tokyo"))
    }

    @Test func filtersPaletteWindowsPinningAttentionAndMRUBounce() {
        let wCurrent = PaletteWindowEntry(
            id: WindowID(rawValue: "w1"),
            windowLabel: "Shell",
            sessionLabel: "Work",
            program: .shell,
            isCurrent: true,
            mruRank: 0
        )
        let wPrev = PaletteWindowEntry(
            id: WindowID(rawValue: "w2"),
            windowLabel: "Codex",
            sessionLabel: "Work",
            program: .codex,
            mruRank: 1
        )
        let wBlocked = PaletteWindowEntry(
            id: WindowID(rawValue: "w3"),
            windowLabel: "Claude Code",
            sessionLabel: "Infra",
            program: .claude,
            attention: .blocked,
            mruRank: 2
        )

        // Empty query puts Needs-You first, then MRU-1 (previous window) before current.
        let empty = filterPaletteWindows([wCurrent, wPrev, wBlocked], query: "")
        #expect(empty.map(\.id) == [wBlocked.id, wPrev.id, wCurrent.id])

        // Fuzzy query matches window or session label.
        let queried = filterPaletteWindows([wCurrent, wPrev, wBlocked], query: "infra")
        #expect(queried.map(\.id) == [wBlocked.id])
    }

    @Test func filtersPaletteLaunchersByNameIdAndCommand() {
        let launchers = [
            AimConfig.PaneLauncher(
                id: "claude", name: "Claude Code", command: "claude",
                args: [], icon: .claude, sandboxed: true, env: [:]
            ),
            AimConfig.PaneLauncher(
                id: "claudep", name: "Claude Personal", command: "claude",
                args: ["--profile", "personal"], icon: .claude,
                sandboxed: true, env: ["CLAUDE_CONFIG_DIR": "~/.claude-p"]
            ),
            AimConfig.PaneLauncher(
                id: "agy", name: "Antigravity", command: "agy",
                args: [], icon: .antigravity, sandboxed: true, env: [:]
            ),
        ]

        #expect(filterPaletteLaunchers(launchers, query: "").count == 3)
        let filtered = filterPaletteLaunchers(launchers, query: "claudep")
        #expect(filtered.first?.id == "claudep")
        let agyOnly = filterPaletteLaunchers(launchers, query: "anti")
        #expect(agyOnly.map(\.id) == ["agy"])
    }

    @Test func buildsActivityInboxSectionsAndFormatsElapsedDurations() {
        let sid = SessionID(rawValue: "s1")
        let bBlocked = BlockID(rawValue: "b_blocked")
        let bWorking = BlockID(rawValue: "b_working")
        let bDone = BlockID(rawValue: "b_done")
        let bIdle = BlockID(rawValue: "b_idle")

        let wBlocked = Window(
            id: WindowID(rawValue: "w_blocked"),
            label: "Claude Blocked",
            layout: .leaf(bBlocked),
            blocks: [
                bBlocked: Block(
                    id: bBlocked,
                    label: "Claude",
                    workingDirectory: "/tmp/a",
                    program: .claude,
                    attentionState: .blocked
                ),
            ],
            focusedBlock: bBlocked
        )
        let wWorking = Window(
            id: WindowID(rawValue: "w_working"),
            label: "Codex Working",
            layout: .leaf(bWorking),
            blocks: [
                bWorking: Block(
                    id: bWorking,
                    label: "Codex",
                    workingDirectory: "/tmp/b",
                    program: .codex,
                    attentionState: .working
                ),
            ],
            focusedBlock: bWorking
        )
        let wDone = Window(
            id: WindowID(rawValue: "w_done"),
            label: "Agy Done",
            layout: .leaf(bDone),
            blocks: [
                bDone: Block(
                    id: bDone,
                    label: "Agy",
                    workingDirectory: "/tmp/c",
                    program: .antigravity,
                    attentionState: .done
                ),
            ],
            focusedBlock: bDone
        )
        let wIdle = Window(
            id: WindowID(rawValue: "w_idle"),
            label: "Shell",
            layout: .leaf(bIdle),
            blocks: [
                bIdle: Block(
                    id: bIdle,
                    label: "zsh",
                    workingDirectory: "/tmp/d",
                    program: .zsh,
                    attentionState: .idle
                ),
            ],
            focusedBlock: bIdle
        )

        let session = Session(id: sid, label: "Main", windows: [wIdle, wDone, wWorking, wBlocked])
        let startedAt = Date(timeIntervalSince1970: 1_000)

        let sections = buildActivityInboxSections(
            sessions: [session],
            pendingPermissions: [],
            unreadWindowIDs: [wDone.id],
            mutedWindowIDs: [wWorking.id],
            workingSince: [bWorking: startedAt]
        )

        #expect(sections.needsYou.map(\.windowID) == [wBlocked.id])
        #expect(sections.working.map(\.windowID) == [wWorking.id])
        #expect(sections.working.first?.isMuted == true)
        #expect(sections.working.first?.workingSince == startedAt)
        #expect(sections.done.map(\.windowID) == [wDone.id])
        #expect(sections.idle.map(\.windowID) == [wIdle.id])

        // Filter narrows across all sections.
        let filtered = buildActivityInboxSections(
            sessions: [session],
            pendingPermissions: [],
            unreadWindowIDs: [wDone.id],
            mutedWindowIDs: [],
            workingSince: [:],
            filter: "codex"
        )
        #expect(filtered.totalCount == 1)
        #expect(filtered.working.map(\.windowID) == [wWorking.id])

        #expect(formatElapsedDuration(0) == "0s")
        #expect(formatElapsedDuration(42) == "42s")
        #expect(formatElapsedDuration(102) == "1m 42s")
        #expect(formatElapsedDuration(3665) == "1h 01m")
    }

    @Test func notificationCenterMutesWindowAndMarksUnread() throws {
        let suite = "dev.nd7.aim.tests.uipolish.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let settings = AppSettings(
            defaults: defaults,
            configURL: tempDir.appendingPathComponent("config.toml"),
            watchConfig: false
        )

        final class LocalSpySink: AimNotificationSink {
            var delivered: [AimNotificationPayload] = []
            var dockBadge: String?
            func requestAuthorizationIfNeeded() {}
            func deliver(_ payload: AimNotificationPayload) { delivered.append(payload) }
            func setDockBadge(_ label: String?) { dockBadge = label }
        }

        let spy = LocalSpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy)

        let sid = SessionID(rawValue: "s1")
        let wid = WindowID(rawValue: "w1")
        let other = WindowID(rawValue: "w2")
        let bid = BlockID(rawValue: "b1")
        let block = Block(id: bid, label: "Claude", workingDirectory: "/tmp", program: .claude)
        let sessions = [
            Session(
                id: sid,
                label: "Work",
                windows: [Window(id: wid, label: "Claude", layout: .leaf(bid), blocks: [bid: block], focusedBlock: bid)]
            ),
        ]

        // Muting suppresses OSC / bell notifications and Dock badge for that window.
        #expect(center.toggleMute(windowID: wid, in: sessions) == true)
        #expect(center.isWindowMuted(wid))
        center.handleOSCNotification(
            title: "Build done",
            body: "All green",
            blockID: bid,
            sessions: sessions,
            isBlockActivelyFocused: false
        )
        #expect(spy.delivered.isEmpty)

        // Unmuting restores delivery.
        #expect(center.toggleMute(windowID: wid, in: sessions) == false)
        center.handleOSCNotification(
            title: "Build done",
            body: "All green",
            blockID: bid,
            sessions: sessions,
            isBlockActivelyFocused: false
        )
        #expect(spy.delivered.count == 1)

        // Mark unread surfaces window in unreadWindowIDs & Dock badge until viewed.
        center.markWindowUnread(wid, in: sessions)
        #expect(center.unreadWindowIDs(in: sessions).contains(wid))
        #expect(spy.dockBadge == "1")
        center.markWindowViewed(wid, in: sessions)
        #expect(!center.unreadWindowIDs(in: sessions).contains(wid))
        #expect(spy.dockBadge == nil)
        _ = other
    }
}
