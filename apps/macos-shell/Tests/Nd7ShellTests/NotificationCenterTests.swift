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
        var dockBadge: String?

        func requestAuthorizationIfNeeded() {
            authRequests += 1
        }

        func deliver(_ payload: AimNotificationPayload) {
            delivered.append(payload)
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
}
