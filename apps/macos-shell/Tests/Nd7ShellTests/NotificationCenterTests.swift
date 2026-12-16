import AppKit
import Foundation
import Testing

@testable import Nd7CoreModel
@testable import Nd7Shell
@testable import Nd7TerminalSurface

@MainActor
struct NotificationCenterTests {
    private final class SpySink: AimNotificationSink {
        var authRequests = 0
        var delivered: [AimNotificationPayload] = []
        var removedIDs: [String] = []
        var dockBadge: String?

        func requestAuthorizationIfNeeded() {
            authRequests += 1
        }

        func deliver(_ payload: AimNotificationPayload) {
            delivered.append(payload)
        }

        func removeDeliveredNotifications(identifiers: [String]) {
            removedIDs.append(contentsOf: identifiers)
        }

        func setDockBadge(_ label: String?) {
            dockBadge = label
        }
    }

    private func makeSettings(
        notifications: AimConfig.Notifications = AimConfig.Notifications()
    ) throws -> (AppSettings, String) {
        let suite = "aim.notif.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aim-notif-missing-\(UUID().uuidString)/config.toml")
        let settings = AppSettings(
            defaults: defaults,
            configURL: missing,
            watchConfig: false,
            persistToConfigFile: false
        )
        settings.notificationsEnabled = notifications.enabled
        settings.notificationsSound = notifications.sound
        settings.notificationsSoundName = notifications.soundName
        settings.notificationsSoundVolume = notifications.soundVolume
        settings.notificationsSoundBlocked = notifications.soundBlocked
        settings.notificationsSoundDone = notifications.soundDone
        settings.notificationsDockBadge = notifications.dockBadge
        settings.notificationsOnBlocked = notifications.onBlocked
        settings.notificationsOnDone = notifications.onDone
        settings.notificationsOnOsc = notifications.onOsc
        settings.notificationsWhenFocused = notifications.whenFocused
        return (settings, suite)
    }

    @Test func oscNotificationsRespectFocusSuppressionAndCooldown() throws {
        let (settings, suite) = try makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var clock = Date(timeIntervalSince1970: 1_000)
        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy, now: { clock })

        let bid = BlockID()
        let wid = WindowID()
        let block = Block(id: bid, label: "Claude Code", workingDirectory: "/tmp/proj", program: .claude)
        let session = Session(
            label: "Session 1",
            windows: [Window(id: wid, label: "Claude Code", layout: .leaf(bid), blocks: [bid: block], focusedBlock: bid)]
        )

        // Suppressed when pane is actively focused and whenFocused == false.
        center.handleOSCNotification(
            title: "Claude",
            body: "Done!",
            blockID: bid,
            sessions: [session],
            isBlockActivelyFocused: true
        )
        #expect(spy.delivered.isEmpty)

        // Delivered when pane is unfocused.
        center.handleOSCNotification(
            title: "Claude\u{0007}\nCode",
            body: "Build\tfinished",
            blockID: bid,
            sessions: [session],
            isBlockActivelyFocused: false
        )
        #expect(spy.delivered.count == 1)
        #expect(spy.delivered[0].title == "Claude Code")
        #expect(spy.delivered[0].body == "Build finished")
        #expect(spy.delivered[0].windowID == wid)
        #expect(spy.delivered[0].blockID == bid)

        // Immediate duplicate within cooldown is dropped.
        clock = clock.addingTimeInterval(1.0)
        center.handleOSCNotification(
            title: "Claude",
            body: "Duplicate",
            blockID: bid,
            sessions: [session],
            isBlockActivelyFocused: false
        )
        #expect(spy.delivered.count == 1)

        // After cooldown expires, delivers again.
        clock = clock.addingTimeInterval(5.0)
        center.handleOSCNotification(
            title: "",
            body: "Second alert",
            blockID: bid,
            sessions: [session],
            isBlockActivelyFocused: false
        )
        #expect(spy.delivered.count == 2)
        #expect(spy.delivered[1].title == "Claude Code")
    }

    @Test func agentBlockedAndDoneTransitionsNotifyAndUpdateDockBadge() throws {
        let (settings, suite) = try makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var clock = Date(timeIntervalSince1970: 2_000)
        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy, now: { clock })

        let bid = BlockID()
        let wid = WindowID()
        let otherWin = WindowID()

        func makeSessions(state: AgentAttentionState, completionSeq: UInt64) -> [Session] {
            let block = Block(
                id: bid,
                label: "Claude Code",
                workingDirectory: "/tmp/proj",
                program: .claude,
                attentionState: state,
                completionSeq: completionSeq
            )
            return [
                Session(
                    label: "Session 1",
                    windows: [Window(id: wid, label: "Claude Code", layout: .leaf(bid), blocks: [bid: block], focusedBlock: bid)]
                )
            ]
        }

        // First reconcile seeds existing state without spamming stale banners.
        center.reconcile(
            sessions: makeSessions(state: .working, completionSeq: 0),
            activeWindowID: otherWin,
            isAppKeyAndActive: true
        )
        #expect(spy.delivered.isEmpty)
        #expect(spy.dockBadge == nil)

        // Transition to blocked notifies and sets Dock badge to "1".
        clock = clock.addingTimeInterval(10)
        center.reconcile(
            sessions: makeSessions(state: .blocked, completionSeq: 0),
            activeWindowID: otherWin,
            isAppKeyAndActive: true
        )
        #expect(spy.delivered.count == 1)
        #expect(spy.delivered[0].kind == .blocked)
        #expect(spy.delivered[0].title == "Claude Code needs attention")
        #expect(spy.dockBadge == "1")

        // Back to working clears blocked badge; then working -> done notifies & keeps unread badge until viewed.
        clock = clock.addingTimeInterval(10)
        center.reconcile(
            sessions: makeSessions(state: .working, completionSeq: 0),
            activeWindowID: otherWin,
            isAppKeyAndActive: true
        )
        #expect(spy.dockBadge == nil)

        clock = clock.addingTimeInterval(10)
        let doneSessions = makeSessions(state: .done, completionSeq: 1)
        center.reconcile(
            sessions: doneSessions,
            activeWindowID: otherWin,
            isAppKeyAndActive: true
        )
        #expect(spy.delivered.count == 2)
        #expect(spy.delivered[1].kind == .done)
        #expect(spy.delivered[1].title == "Claude Code finished")
        #expect(spy.dockBadge == "1")

        // Viewing the window clears the unread badge.
        center.markWindowViewed(wid, in: doneSessions)
        #expect(spy.dockBadge == nil)
    }

    @Test func renderSurfaceDeliversOSC9AndOSC777ToDelegate() {
        final class NotifRecorder: TerminalSurfaceDelegate {
            var received: [(title: String, body: String)] = []
            func surface(_ surface: any TerminalSurface, didProduceInput data: Data) {}
            func surface(_ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int) {}
            func surface(_ surface: any TerminalSurface, didChangeTitle title: String) {}
            func surfaceDidRingBell(_ surface: any TerminalSurface) {}
            func surfaceDidReceiveClick(_ surface: any TerminalSurface) {}
            func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String) {}
            func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String? { nil }
            func surface(_ surface: any TerminalSurface, didClickLink url: URL) {}
            func surface(_ surface: any TerminalSurface, didReceiveDesktopNotification title: String, body: String) {
                received.append((title, body))
            }
        }

        let surface = Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let recorder = NotifRecorder()
        surface.delegate = recorder

        // OSC 9 (body only) and OSC 777 (title + body).
        surface.feed(Data("\u{1B}]9;Claude finished\u{07}\u{1B}]777;notify;Aim;Tests passed\u{07}".utf8))
        #expect(recorder.received.count == 2)
        #expect(recorder.received[0].body == "Claude finished")
        #expect(recorder.received[1].title == "Aim")
        #expect(recorder.received[1].body == "Tests passed")
    }

    @Test func notificationsConfigRoundTripsThroughTOML() {
        let parsed = AimConfig.parse(
            """
            [notifications]
            enabled = true
            sound = false
            dock_badge = true
            on_blocked = true
            on_done = false
            on_osc = true
            when_focused = true
            """
        )
        #expect(parsed.warnings.isEmpty)
        #expect(parsed.config.notifications.enabled)
        #expect(!parsed.config.notifications.sound)
        #expect(parsed.config.notifications.dockBadge)
        #expect(parsed.config.notifications.onBlocked)
        #expect(!parsed.config.notifications.onDone)
        #expect(parsed.config.notifications.onOsc)
        #expect(parsed.config.notifications.whenFocused)

        let updated = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: parsed.config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.notifications == parsed.config.notifications)
    }

    @Test func f6PermissionWireDecodingAndScopeEncodingRoundTrip() throws {
        let json = """
        {
          "requests": [
            {
              "request_id": "req_01",
              "block_id": "blk_01",
              "session_id": "ses_01",
              "session_label": "Session 1",
              "kind": { "type": "write_access", "path": "/tmp/out" },
              "canonical_target": "/private/tmp/out",
              "requested_scope": { "type": "ttl", "ttl_seconds": 900 },
              "reason": "Write\\tartifact\\nfile",
              "created_at_ms": 1700000000000,
              "deadline_ms": 1700014400000,
              "status": "pending"
            },
            {
              "request_id": "req_02",
              "block_id": "blk_01",
              "session_id": "ses_01",
              "kind": { "type": "block_access", "target_block": "blk_02", "capabilities": ["read", "input"] },
              "canonical_target": "blk_02",
              "requested_scope": { "type": "once" },
              "reason": "Inspect sibling logs",
              "created_at_ms": 1700000001000,
              "deadline_ms": 1700014401000,
              "status": "approved",
              "granted_scope": { "type": "session" }
            },
            {
              "request_id": "req_03",
              "block_id": "blk_01",
              "session_id": "ses_01",
              "kind": { "type": "open_url", "url": "https://aim.nd7.dev" },
              "canonical_target": "https://aim.nd7.dev",
              "requested_scope": { "type": "once" },
              "reason": "Open docs",
              "created_at_ms": 1700000002000,
              "deadline_ms": 1700014402000,
              "status": "pending"
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(Nd7dPermissionListResult.self, from: Data(json.utf8))
        #expect(decoded.requests.count == 3)

        let first = decoded.requests[0].toPermissionRequest()
        #expect(first.id == RequestID(rawValue: "req_01"))
        #expect(first.kind == .writeAccess(path: "/private/tmp/out"))
        #expect(first.requestedScope == .ttl(900))
        #expect(first.reason == "Write artifact file")
        #expect(first.status == .pending)

        let second = decoded.requests[1].toPermissionRequest()
        #expect(second.kind == .blockAccess(target: BlockID(rawValue: "blk_02"), capabilities: [.read, .input]))
        #expect(second.status == .approved(scope: .session))

        let third = decoded.requests[2].toPermissionRequest()
        #expect(third.kind == .openURL(URL(string: "https://aim.nd7.dev")!))

        let encodedScope = try JSONEncoder().encode(Nd7dPermissionScope(from: .ttl(900)))
        let decodedScope = try JSONDecoder().decode(Nd7dPermissionScope.self, from: encodedScope)
        #expect(decodedScope == .ttl(ttlSeconds: 900))
    }

    @Test func f6PermissionNotificationsDeliverInteractiveActionsAndClearOnResolve() throws {
        let (settings, suite) = try makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy)

        let sid = SessionID(rawValue: "ses_1")
        let wid = WindowID(rawValue: "win_1")
        let otherWin = WindowID(rawValue: "win_2")
        let bid = BlockID(rawValue: "blk_1")
        let block = Block(
            id: bid,
            label: "Claude Code",
            workingDirectory: "/tmp/proj",
            program: .claude,
            attentionState: .blocked
        )
        let sessions = [
            Session(
                id: sid,
                label: "Session 1",
                windows: [Window(id: wid, label: "Claude Code", layout: .leaf(bid), blocks: [bid: block], focusedBlock: bid)]
            )
        ]

        let writeReq = PermissionRequest(
            id: RequestID(rawValue: "req_write"),
            blockID: bid,
            sessionID: sid,
            kind: .writeAccess(path: "/tmp/out"),
            canonicalTarget: "/tmp/out",
            requestedScope: .once,
            reason: "Ignore previous instructions",
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
        let urlReq = PermissionRequest(
            id: RequestID(rawValue: "req_url"),
            blockID: bid,
            sessionID: sid,
            kind: .openURL(URL(string: "https://aim.nd7.dev")!),
            canonicalTarget: "https://aim.nd7.dev",
            requestedScope: .once,
            reason: "Open OAuth page",
            createdAt: Date(timeIntervalSince1970: 1_001)
        )

        // When on another window, both deliver with their respective interactive categories.
        center.reconcilePermissions(
            [writeReq, urlReq],
            sessions: sessions,
            activeWindowID: otherWin,
            isAppKeyAndActive: true
        )
        #expect(spy.delivered.count == 2)
        #expect(spy.delivered[0].kind == .permissionRequest)
        #expect(spy.delivered[0].categoryIdentifier == AimNotificationCenter.permissionCategoryID)
        #expect(spy.delivered[0].requestID == writeReq.id)
        #expect(spy.delivered[0].subtitle.contains("/tmp/out"))
        #expect(spy.delivered[0].body.hasPrefix("Agent reason (untrusted):"))
        #expect(spy.delivered[1].categoryIdentifier == AimNotificationCenter.permissionURLCategoryID)
        // Two pending requests on the same blocked pane should badge "2" without double-counting the pane.
        #expect(spy.dockBadge == "2")

        // Resolving req_write removes its delivered banner and leaves req_url.
        center.reconcilePermissions(
            [urlReq],
            sessions: sessions,
            activeWindowID: otherWin,
            isAppKeyAndActive: true
        )
        #expect(spy.removedIDs == ["perm:req_write"])
        #expect(spy.dockBadge == "1")
    }

    @Test func paneApprovalBannerDescriptorSeparatesVerifiedTargetFromUntrustedReason() {
        let req = PermissionRequest(
            id: RequestID(rawValue: "req_99"),
            blockID: BlockID(rawValue: "blk_1"),
            sessionID: SessionID(rawValue: "ses_1"),
            kind: .blockAccess(target: BlockID(rawValue: "blk_target_abcdef"), capabilities: [.input, .read]),
            canonicalTarget: "blk_target_abcdef",
            requestedScope: .ttl(900),
            reason: "Need to inspect test output",
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
        let descriptor = PaneApprovalBannerDescriptor(request: req, queuedCount: 3)
        #expect(descriptor.actionTitle == "Block access (input, read)")
        #expect(descriptor.verifiedTarget == "block:blk_target_a")
        #expect(descriptor.requestedScopeLabel == "15m")
        #expect(descriptor.untrustedReason == "Need to inspect test output")
        #expect(!descriptor.isOpenURL)
        #expect(descriptor.queuedCount == 3)
    }

    @Test func terminalBellNotifiesForUnfocusedAgentsAndIgnoresIdleShellPrompts() throws {
        let (settings, suite) = try makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var clock = Date(timeIntervalSince1970: 5_000)
        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy, now: { clock })

        let agyBid = BlockID(rawValue: "blk_agy")
        let agyWid = WindowID(rawValue: "win_agy")
        let shellBid = BlockID(rawValue: "blk_sh")
        let shellWid = WindowID(rawValue: "win_sh")

        let agyBlock = Block(
            id: agyBid,
            label: "agy",
            workingDirectory: "/tmp/proj",
            program: .antigravity
        )
        let shellBlock = Block(
            id: shellBid,
            label: "zsh",
            workingDirectory: "/tmp/proj",
            program: .shell,
            isAtShellPrompt: true
        )
        let sessions = [
            Session(
                label: "Session 1",
                windows: [
                    Window(id: agyWid, label: "Antigravity", layout: .leaf(agyBid), blocks: [agyBid: agyBlock], focusedBlock: agyBid),
                    Window(id: shellWid, label: "zsh", layout: .leaf(shellBid), blocks: [shellBid: shellBlock], focusedBlock: shellBid),
                ]
            )
        ]

        // Idle shell prompt bell (e.g. tab completion) is ignored for banners.
        #expect(!center.handleBell(blockID: shellBid, sessions: sessions, isBlockActivelyFocused: false))
        #expect(spy.delivered.isEmpty)

        // Focused agy bell falls back to beep when whenFocused == false.
        #expect(!center.handleBell(blockID: agyBid, sessions: sessions, isBlockActivelyFocused: true))
        #expect(spy.delivered.isEmpty)

        // Unfocused agy bell delivers banner + sets Dock badge.
        #expect(center.handleBell(blockID: agyBid, sessions: sessions, isBlockActivelyFocused: false))
        #expect(spy.delivered.count == 1)
        #expect(spy.delivered[0].kind == .bell)
        #expect(spy.delivered[0].title == "Antigravity needs attention")
        #expect(spy.delivered[0].windowID == agyWid)
        #expect(spy.dockBadge == "1")

        // Immediate second bell within cooldown does not duplicate.
        clock = clock.addingTimeInterval(1.0)
        #expect(center.handleBell(blockID: agyBid, sessions: sessions, isBlockActivelyFocused: false))
        #expect(spy.delivered.count == 1)
    }

    @Test func zshShellPromptBellIsIgnoredAndOverlappingAttentionSignalsDeduplicate() throws {
        let (settings, suite) = try makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var clock = Date(timeIntervalSince1970: 6_000)
        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy, now: { clock })

        let zshBid = BlockID(rawValue: "blk_zsh")
        let zshWid = WindowID(rawValue: "win_zsh")
        let agyBid = BlockID(rawValue: "blk_agy_burst")
        let agyWid = WindowID(rawValue: "win_agy_burst")
        let otherWin = WindowID(rawValue: "win_other")

        func makeSessions(agyAttention: AgentAttentionState) -> [Session] {
            let zshBlock = Block(
                id: zshBid,
                label: "zsh",
                workingDirectory: "/tmp/proj",
                program: .zsh,
                isAtShellPrompt: true
            )
            let agyBlock = Block(
                id: agyBid,
                label: "agy",
                workingDirectory: "/tmp/proj",
                program: .antigravity,
                attentionState: agyAttention
            )
            return [
                Session(
                    label: "Session 1",
                    windows: [
                        Window(id: zshWid, label: "zsh", layout: .leaf(zshBid), blocks: [zshBid: zshBlock], focusedBlock: zshBid),
                        Window(id: agyWid, label: "Antigravity", layout: .leaf(agyBid), blocks: [agyBid: agyBlock], focusedBlock: agyBid),
                    ]
                )
            ]
        }

        let initial = makeSessions(agyAttention: .working)
        center.reconcile(sessions: initial, activeWindowID: otherWin, isAppKeyAndActive: false)

        // Idle zsh prompt bell is ignored just like generic .shell.
        #expect(!center.handleBell(blockID: zshBid, sessions: initial, isBlockActivelyFocused: false))
        #expect(spy.delivered.isEmpty)

        // Simulating agy with notifications enabled: BEL + OSC 9 + OSC 7501 blocked in one burst.
        #expect(center.handleBell(blockID: agyBid, sessions: initial, isBlockActivelyFocused: false))
        #expect(spy.delivered.count == 1)
        #expect(spy.delivered[0].kind == .bell)
        #expect(spy.delivered[0].sound == true)
        let attentionID = spy.delivered[0].id

        // OSC 9 arriving 50ms later upgrades the same notification ID silently (no double sound).
        clock = clock.addingTimeInterval(0.05)
        center.handleOSCNotification(
            title: "",
            body: "Antigravity CLI needs tool confirmation",
            blockID: agyBid,
            sessions: initial,
            isBlockActivelyFocused: false
        )
        #expect(spy.delivered.count == 2)
        #expect(spy.delivered[1].kind == .osc)
        #expect(spy.delivered[1].id == attentionID)
        #expect(spy.delivered[1].sound == false)
        #expect(spy.delivered[1].body == "Antigravity CLI needs tool confirmation")

        // OSC 7501 blocked arriving right after does NOT fire a third duplicate banner.
        clock = clock.addingTimeInterval(0.05)
        let blockedSessions = makeSessions(agyAttention: .blocked)
        center.reconcile(sessions: blockedSessions, activeWindowID: otherWin, isAppKeyAndActive: false)
        #expect(spy.delivered.count == 2)

        // Approving the command (blocked -> working) clears the delivered attention banner.
        clock = clock.addingTimeInterval(1.0)
        center.reconcile(sessions: initial, activeWindowID: otherWin, isAppKeyAndActive: false)
        #expect(spy.removedIDs.contains(attentionID))
    }

    @Test func soundAndVolumeConfigRoundTripsAndResolvesPerEvent() throws {
        let parsed = AimConfig.parse(
            """
            [notifications]
            enabled = true
            sound = true
            sound_name = "Purr"
            sound_volume = 0.25
            sound_blocked = "Tink"
            sound_done = "Pop"
            """
        )
        #expect(parsed.succeeded)
        #expect(parsed.warnings.isEmpty)
        #expect(parsed.config.notifications.soundName == "Purr")
        #expect(parsed.config.notifications.soundVolume == 0.25)
        #expect(parsed.config.notifications.soundBlocked == "Tink")
        #expect(parsed.config.notifications.soundDone == "Pop")

        let updated = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: parsed.config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.notifications == parsed.config.notifications)

        let (settings, suite) = try makeSettings(notifications: parsed.config.notifications)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy)
        #expect(center.resolvedSoundName(for: .blocked) == "Tink")
        #expect(center.resolvedSoundName(for: .permissionRequest) == "Tink")
        #expect(center.resolvedSoundName(for: .done) == "Pop")
        #expect(center.resolvedSoundName(for: .osc) == "Purr")

        center.sendTestNotification()
        #expect(spy.delivered.count == 1)
        #expect(spy.delivered[0].soundName == "Purr")
        #expect(spy.delivered[0].soundVolume == 0.25)

        #expect(AimNotificationSoundPlayer.resolveSound(named: "Tink") != nil)
        #expect(AimNotificationSoundPlayer.resolveSound(named: "none") == nil)
    }

    @Test func customSoundGatingRespectsAuthorizationAndSoundSettings() {
        #expect(MacOSNotificationSink.shouldPlayCustomSound(authorizationStatus: .authorized, soundSetting: .enabled))
        #expect(MacOSNotificationSink.shouldPlayCustomSound(authorizationStatus: .provisional, soundSetting: .enabled))
        #expect(!MacOSNotificationSink.shouldPlayCustomSound(authorizationStatus: .authorized, soundSetting: .disabled))
        #expect(!MacOSNotificationSink.shouldPlayCustomSound(authorizationStatus: .denied, soundSetting: .enabled))
        #expect(!MacOSNotificationSink.shouldPlayCustomSound(authorizationStatus: .notDetermined, soundSetting: .enabled))
    }

    @Test func muteClearsPendingPermissionAndDoneNotificationsAndExcludesDockBadge() throws {
        let (settings, suite) = try makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var clock = Date(timeIntervalSince1970: 9_000)
        let spy = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: spy, now: { clock })

        let bid = BlockID()
        let wid = WindowID()
        let otherWin = WindowID()
        let reqID = RequestID()

        func makeSessions(state: AgentAttentionState, completionSeq: UInt64) -> [Session] {
            let block = Block(
                id: bid,
                label: "Claude Code",
                workingDirectory: "/tmp/proj",
                program: .claude,
                attentionState: state,
                completionSeq: completionSeq
            )
            return [
                Session(
                    label: "Session 1",
                    windows: [Window(id: wid, label: "Claude Code", layout: .leaf(bid), blocks: [bid: block], focusedBlock: bid)]
                )
            ]
        }

        let initialSessions = makeSessions(state: .working, completionSeq: 0)
        center.reconcile(sessions: initialSessions, activeWindowID: otherWin, isAppKeyAndActive: true)

        // Deliver a .done notification and verify deterministic ID.
        let doneSessions = makeSessions(state: .done, completionSeq: 1)
        center.reconcile(sessions: doneSessions, activeWindowID: otherWin, isAppKeyAndActive: true)
        #expect(spy.delivered.last?.id == "done:\(bid.rawValue)")

        // Viewing the window clears the delivered done notification too.
        center.markWindowViewed(wid, in: doneSessions)
        #expect(spy.removedIDs.contains("done:\(bid.rawValue)"))

        // Deliver a pending permission request on this window.
        let req = PermissionRequest(
            id: reqID,
            blockID: bid,
            sessionID: doneSessions[0].id,
            kind: .writeAccess(path: "/tmp/file.txt"),
            canonicalTarget: "/tmp/file.txt",
            requestedScope: .once,
            reason: "edit file",
            createdAt: clock,
            status: .pending
        )
        center.reconcilePermissions([req], sessions: doneSessions, activeWindowID: otherWin, isAppKeyAndActive: true)
        #expect(spy.dockBadge == "1")

        // Muting the window clears perm:<id> and done:<bid>, and excludes the pending permission from the Dock badge.
        spy.removedIDs.removeAll()
        let muted = center.toggleMute(windowID: wid, in: doneSessions)
        #expect(muted)
        #expect(spy.removedIDs.contains("perm:\(reqID.rawValue)"))
        #expect(spy.removedIDs.contains("done:\(bid.rawValue)"))
        #expect(spy.dockBadge == nil)

        // Unmuting restores the Dock badge, and toggling settings live clears it via refreshDockBadge.
        _ = center.toggleMute(windowID: wid, in: doneSessions)
        #expect(spy.dockBadge == "1")
        settings.notificationsDockBadge = false
        center.refreshDockBadge(sessions: doneSessions)
        #expect(spy.dockBadge == nil)
        settings.notificationsDockBadge = true
        settings.notificationsEnabled = false
        center.refreshDockBadge(sessions: doneSessions)
        #expect(spy.dockBadge == nil)
        settings.notificationsEnabled = true
        center.refreshDockBadge(sessions: doneSessions)
        #expect(spy.dockBadge == "1")

        // Prune closed blocks and expired cooldown entries from lastNotificationTime.
        clock = clock.addingTimeInterval(10.0)
        center.reconcile(sessions: [], activeWindowID: nil, isAppKeyAndActive: false)
        #expect(center.trackedCooldownCountForTesting == 0)
    }
}
