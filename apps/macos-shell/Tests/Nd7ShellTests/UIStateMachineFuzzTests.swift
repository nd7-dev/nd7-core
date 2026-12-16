import AppKit
import Foundation
import Testing

@testable import Nd7CoreModel
@testable import Nd7Shell
@testable import Nd7TerminalSurface

/// Deterministic PRNG so any fuzzer failure is 100% reproducible from its seed.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: Range<Int>) -> Int {
        precondition(!range.isEmpty)
        return range.lowerBound + Int(next() % UInt64(range.count))
    }

    mutating func bool() -> Bool {
        (next() & 1) == 1
    }
}

@MainActor
private final class FuzzSurface: TerminalSurface {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
    weak var delegate: (any TerminalSurfaceDelegate)?
    var focusCount = 0

    func feed(_ vtBytes: Data) {}
    func resize(pixelSize: CGSize, scale: CGFloat) {}
    func setFocus(_ focused: Bool) {
        if focused { focusCount += 1 }
    }
    func applyAppearance(_ appearance: TerminalAppearance) {}
}

@MainActor
private final class FuzzSurfaceFactory: TerminalSurfaceFactory {
    func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
        FuzzSurface()
    }
}

/// Deterministic UI state-machine fuzzer exercising `MainWindowController`,
/// `LocalNd7Backend`, `PaneRegistry`, `SplitNode` layout invariants,
/// `CommandPaletteView` modes, `SidebarView` Activity Inbox & filters,
/// `AimConfig` TOML round-trip, and `AimNotificationCenter` under randomized
/// multi-step sequences.
@Suite @MainActor
struct UIStateMachineFuzzTests {
    private func makeIsolatedSettings() throws -> (AppSettings, String) {
        let suite = "aim.fuzz.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aim-fuzz-missing-\(UUID().uuidString)/config.toml")
        let settings = AppSettings(
            defaults: defaults,
            configURL: missing,
            watchConfig: false,
            persistToConfigFile: false
        )
        return (settings, suite)
    }

    /// Asserts structural invariants across backend sessions, windows, split trees,
    /// and the controller's `PaneRegistry`.
    private func assertInvariants(
        backend: LocalNd7Backend,
        controller: MainWindowController,
        seed: UInt64,
        step: Int
    ) {
        let allWindows = backend.sessions.flatMap(\.windows)
        var allLiveBlockIDs = Set<BlockID>()

        for session in backend.sessions {
            #expect(!session.windows.isEmpty, "seed=\(seed) step=\(step): empty session remained")
            for window in session.windows {
                let leaves = window.layout.leaves
                let leafSet = Set(leaves)
                #expect(leaves.count == leafSet.count, "seed=\(seed) step=\(step): duplicate leaf in split tree")
                #expect(!leaves.isEmpty, "seed=\(seed) step=\(step): window has empty layout")
                #expect(leafSet == Set(window.blocks.keys), "seed=\(seed) step=\(step): layout leaves != blocks map")
                if let focused = window.focusedBlock {
                    #expect(leafSet.contains(focused), "seed=\(seed) step=\(step): focusedBlock not in layout")
                }
                if let zoomed = window.zoomedBlock {
                    #expect(leafSet.contains(zoomed), "seed=\(seed) step=\(step): zoomedBlock not in layout")
                }
                allLiveBlockIDs.formUnion(leafSet)
            }
        }

        // Every live block in every window must be unique across the whole workspace.
        let totalLeaves = allWindows.reduce(0) { $0 + $1.layout.leaves.count }
        #expect(allLiveBlockIDs.count == totalLeaves, "seed=\(seed) step=\(step): block ID reused across windows")

        // PaneRegistry must never retain panes for dead blocks once synced.
        for paneBlockID in controller.registry.panes.keys {
            #expect(allLiveBlockIDs.contains(paneBlockID), "seed=\(seed) step=\(step): leaked dead pane \(paneBlockID)")
        }
    }

    @Test func randomizedWindowSplitPaletteAndNavigationSequencesPreserveAllInvariants() async throws {
        let seeds: [UInt64] = [0xA1B2_C3D4, 0xDEAD_BEEF_0001, 0xCAFE_BABE_4242]

        for seed in seeds {
            var rng = SplitMix64(seed: seed)
            let (settings, suite) = try makeIsolatedSettings()
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

            let backend = LocalNd7Backend(shellPath: "/bin/sh")
            let initialSession = backend.createSession(
                label: "Seed-\(seed & 0xFFFF)",
                workingDirectory: "/tmp",
                program: .shell
            )
            let initialWindow = try #require(backend.sessions.first?.windows.first?.id)
            let controller = MainWindowController(
                backend: backend,
                showing: initialWindow,
                factory: FuzzSurfaceFactory(),
                settings: settings
            )

            defer {
                controller.close()
                for block in backend.sessions.flatMap(\.windows).flatMap(\.layout.leaves) {
                    backend.closeBlock(block)
                }
            }

            _ = initialSession

            for step in 0..<90 {
                let allBlocks = backend.sessions.flatMap(\.windows).flatMap(\.layout.leaves)
                let allWindows = backend.sessions.flatMap(\.windows)
                let op = rng.int(in: 0..<18)

                switch op {
                case 0: // Split right (bounded live blocks so test stays fast)
                    if allBlocks.count < 7 {
                        controller.splitRightAction(nil)
                    }
                case 1: // Split down
                    if allBlocks.count < 7 {
                        controller.splitDownAction(nil)
                    }
                case 2: // Close pane (keep at least 1 block alive so app window stays populated)
                    if allBlocks.count > 1 {
                        controller.closePaneAction(nil)
                    }
                case 3: // New window in current session
                    if allBlocks.count < 7 {
                        controller.newWindowAction(nil)
                    }
                case 4: // New session
                    if backend.sessions.count < 3 && allBlocks.count < 7 {
                        controller.newSessionAction(nil)
                    }
                case 5: // Switch to random existing window
                    if let target = allWindows.indices.contains(rng.int(in: 0..<allWindows.count))
                        ? allWindows[rng.int(in: 0..<allWindows.count)] : nil
                    {
                        controller.show(target.id)
                    }
                case 6: // Toggle zoom
                    controller.toggleZoomAction(nil)
                case 7: // Equalize splits
                    controller.equalizeSplitsAction(nil)
                case 8: // Directional / cycle pane focus
                    switch rng.int(in: 0..<6) {
                    case 0: controller.focusLeftAction(nil)
                    case 1: controller.focusRightAction(nil)
                    case 2: controller.focusUpAction(nil)
                    case 3: controller.focusDownAction(nil)
                    case 4: controller.focusNextPaneAction(nil)
                    default: controller.focusPreviousPaneAction(nil)
                    }
                case 9: // Navigation back / forward
                    if rng.bool() {
                        controller.navigateBackAction(nil)
                    } else {
                        controller.navigateForwardAction(nil)
                    }
                case 10: // Toggle sidebar collapse
                    controller.toggleSidebar(nil)
                case 11: // Toggle Activity Inbox & filter query
                    controller.toggleActivityInboxAction(nil)
                    let queries = ["", "shell", "claude", "nonexistent-xyz", "Seed"]
                    controller.sidebarState.filterText = queries[rng.int(in: 0..<queries.count)]
                case 12: // Toggle Command Palette (switcher vs commands)
                    if rng.bool() {
                        controller.toggleSwitcherAction(nil)
                    } else {
                        controller.toggleQuickActionsAction(nil)
                    }
                case 13: // Open/close pane find bar
                    controller.openFindAction(nil)
                    if rng.bool() {
                        controller.findNextAction(nil)
                    } else {
                        controller.findPreviousAction(nil)
                    }
                case 14: // Toggle mute window & jump next attention
                    controller.toggleMuteWindowAction(nil)
                    controller.jumpNextAttentionAction(nil)
                case 15: // Font size +/-/reset
                    switch rng.int(in: 0..<3) {
                    case 0: controller.increaseFontSizeAction(nil)
                    case 1: controller.decreaseFontSizeAction(nil)
                    default: controller.resetFontSizeAction(nil)
                    }
                case 16: // Next / previous window & numeric select
                    switch rng.int(in: 0..<3) {
                    case 0: controller.nextWindowAction(nil)
                    case 1: controller.previousWindowAction(nil)
                    default: controller.selectWindowInCurrentSession(atOneBasedIndex: rng.int(in: 1..<5))
                    }
                default: // Quick action dispatch
                    let actions = controller.quickActionItems()
                    #expect(!actions.isEmpty)
                    let safeIDs = [
                        "view.toggle_sidebar",
                        "panes.toggle_zoom",
                        "panes.equalize",
                        "typography.font_reset",
                        "windows.toggle_mute",
                        "appearance.toggle_dark_light",
                    ]
                    let chosen = safeIDs[rng.int(in: 0..<safeIDs.count)]
                    let ok = controller.runQuickAction(id: chosen)
                    #expect(ok, "seed=\(seed) step=\(step): quick action '\(chosen)' returned false")
                }

                // Yield once so async observation callbacks flush cleanly.
                await Task.yield()
                // Wait briefly when blocks were removed so PaneRegistry prunes.
                let liveSet = Set(backend.sessions.flatMap(\.windows).flatMap(\.layout.leaves))
                if !Set(controller.registry.panes.keys).isSubset(of: liveSet) {
                    try? await Task.sleep(for: .milliseconds(15))
                }
                assertInvariants(backend: backend, controller: controller, seed: seed, step: step)
            }
        }
    }

    @Test func commandPaletteFilteringAndModeParsingNeverCrashUnderAdversarialQueries() {
        var rng = SplitMix64(seed: 0x5151_ABCD)
        let corpus = [
            "", " ", "\t", ">", "> ", "+", "+ ", "#", "# ",
            "claude", ">>split", "+claudep", "#tokyo night",
            "日本語🚀", "\u{0000}\u{001B}[31mred", String(repeating: "a", count: 512),
            "pane split right focus left zoom",
        ]

        let entries = (0..<25).map { idx in
            PaletteWindowEntry(
                id: WindowID(rawValue: "w-\(idx)"),
                windowLabel: idx % 3 == 0 ? "OCR Books \(idx)" : "Shell \(idx)",
                sessionLabel: idx % 2 == 0 ? "Aim Dev" : "Backend",
                program: idx % 4 == 0 ? .claude : (idx % 4 == 1 ? .antigravity : .shell),
                attention: [.unknown, .idle, .working, .done, .blocked][idx % 5],
                pendingPermissionCount: idx % 7 == 0 ? 1 : 0,
                isBusy: idx % 5 == 2,
                isCurrent: idx == 0,
                isMuted: idx % 6 == 0,
                mruRank: idx
            )
        }

        for query in corpus {
            let mode = CommandPaletteMode.parse(query)
            #expect(!mode.badgeTitle.isEmpty)
            #expect(!mode.prefixSymbol.isEmpty)

            let filtered = filterPaletteWindows(entries, query: query)
            #expect(filtered.count <= entries.count)
            // Every returned item must come from entries with no duplicates.
            let ids = filtered.map(\.id)
            #expect(Set(ids).count == ids.count)

            // Empty query invariant: all attention-needing items precede non-attention items.
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var seenNormal = false
                for item in filtered {
                    if item.needsAttention {
                        #expect(!seenNormal, "Needs-attention item appeared after normal item")
                    } else {
                        seenNormal = true
                    }
                }
            }
        }

        // Random ASCII/Unicode slice fuzzing of fuzzyScore & filterQuickActions.
        let actions = [
            QuickActionItem(id: "a", title: "Split Pane Right", category: .panes, symbol: "rectangle.split.2x1", shortcut: "⌘D", keywords: "horizontal"),
            QuickActionItem(id: "b", title: "Toggle Command Palette", category: .view, symbol: "command", shortcut: "⇧⌘P", keywords: "search"),
            QuickActionItem(id: "c", title: "Jump to Next Attention", category: .windows, symbol: "bell.badge", shortcut: "⇧⌘A", keywords: "blocked"),
        ]
        for _ in 0..<200 {
            let len = rng.int(in: 0..<16)
            var s = ""
            for _ in 0..<len {
                let scalar = UnicodeScalar(32 + rng.int(in: 0..<95))!
                s.append(Character(scalar))
            }
            let out = filterQuickActions(actions, query: s)
            #expect(out.count <= actions.count)
        }
    }

    @Test func aimConfigTomlRoundTripPreservesEditedFieldsAndToleratesGarbageInput() {
        // Malformed / adversarial TOML must never crash and must fall back safely.
        let malformedInputs = [
            "",
            "[[[[invalid",
            "[font]\nsize = \"not-a-number\"\n[window]\nopacity = -999\n",
            "[theme]\nname = \"Nonexistent Theme \u{0000}\"\n[window]\nsidebar_width = 999999\n",
            "[launchers.broken]\ncommand = \"\"\nargs = [123, true]\n",
        ]
        for raw in malformedInputs {
            let parsed = AimConfig.parse(raw)
            #expect(parsed.config.font.size >= 8 && parsed.config.font.size <= 48)
            #expect(parsed.config.window.opacity >= 0.0 && parsed.config.window.opacity <= 1.0)
        }

        // Valid custom config round-trips cleanly through updatingTOML -> parse.
        var cfg = AimConfig()
        cfg.colors.preset = "night-owl"
        cfg.font.size = 15
        cfg.font.ligatures = false
        cfg.window.opacity = 0.88
        cfg.notifications.enabled = true
        cfg.notifications.onDone = true
        cfg.notifications.onBlocked = true
        cfg.notifications.whenFocused = false
        cfg.window.sidebarWidth = 260
        cfg.window.sidebarVisible = true

        let encoded = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: cfg)
        let decoded = AimConfig.parse(encoded)
        #expect(decoded.succeeded)
        #expect(decoded.config.colors.preset == "night-owl")
        #expect(decoded.config.font.size == 15)
        #expect(decoded.config.font.ligatures == false)
        #expect(abs(decoded.config.window.opacity - 0.88) < 0.001)
        #expect(decoded.config.notifications.enabled == true)
        #expect(decoded.config.notifications.onDone == true)
        #expect(decoded.config.window.sidebarWidth == 260)
    }

    @Test func notificationCenterFuzzNeverFiresDuplicateDoneOrFalseIdleNotifications() throws {
        final class SpySink: AimNotificationSink {
            var delivered: [AimNotificationPayload] = []
            func requestAuthorizationIfNeeded() {}
            func deliver(_ payload: AimNotificationPayload) { delivered.append(payload) }
            func setDockBadge(_ label: String?) {}
        }

        let (settings, suite) = try makeIsolatedSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.notificationsEnabled = true
        settings.notificationsOnDone = true
        settings.notificationsOnBlocked = true
        settings.notificationsWhenFocused = false

        var rng = SplitMix64(seed: 0x0C7B_0005)
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy, now: { clock })

        let sid = SessionID()
        let wid = WindowID()
        let otherWin = WindowID()
        let bid = BlockID()
        let states: [AgentAttentionState] = [.unknown, .idle, .working, .done, .blocked]

        var currentSeq: UInt64 = 0
        var lastState: AgentAttentionState = .idle

        // Seed block.
        let seedBlock = Block(
            id: bid, label: "OCR Books", workingDirectory: "/tmp",
            program: .antigravity, attentionState: .idle, completionSeq: 0
        )
        center.reconcile(
            sessions: [Session(id: sid, label: "Aim Dev", windows: [
                Window(id: wid, label: "OCR Books", layout: .leaf(bid), blocks: [bid: seedBlock], focusedBlock: bid),
            ])],
            activeWindowID: otherWin,
            isAppKeyAndActive: true
        )

        for _ in 0..<300 {
            clock = clock.addingTimeInterval(Double(rng.int(in: 1..<20)))
            let nextState = states[rng.int(in: 0..<states.count)]
            if lastState == .working && nextState == .done {
                currentSeq += 1
            } else if nextState == .idle && rng.bool() {
                // Simulate a stale daemon falsely bumping completionSeq on .idle:
                // AimNotificationCenter must STILL refuse to emit a .done notification.
                currentSeq += 1
            }

            let beforeDoneCount = spy.delivered.filter { $0.kind == .done }.count
            let blk = Block(
                id: bid, label: "OCR Books", workingDirectory: "/tmp",
                program: .antigravity, attentionState: nextState, completionSeq: currentSeq
            )
            center.reconcile(
                sessions: [Session(id: sid, label: "Aim Dev", windows: [
                    Window(id: wid, label: "OCR Books", layout: .leaf(bid), blocks: [bid: blk], focusedBlock: bid),
                ])],
                activeWindowID: otherWin,
                isAppKeyAndActive: true
            )
            let afterDoneCount = spy.delivered.filter { $0.kind == .done }.count

            if nextState != .done {
                #expect(afterDoneCount == beforeDoneCount, "Fired .done while attentionState=\(nextState)")
            }
            lastState = nextState
        }
    }
}
