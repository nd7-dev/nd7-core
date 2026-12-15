import AppKit
import Foundation
import UserNotifications

import Nd7CoreModel

/// A ready-to-deliver notification payload produced by Aim for either terminal
/// `OSC 9`/`OSC 777` sequences or `nd7d` agent attention transitions.
public struct AimNotificationPayload: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case osc
        case blocked
        case done
        case test
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let subtitle: String
    public let body: String
    public let sound: Bool
    public let windowID: WindowID?
    public let blockID: BlockID?

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        title: String,
        subtitle: String = "",
        body: String,
        sound: Bool = true,
        windowID: WindowID? = nil,
        blockID: BlockID? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = sanitizeNotificationText(title, maxBytes: 120)
        self.subtitle = sanitizeNotificationText(subtitle, maxBytes: 120)
        self.body = sanitizeNotificationText(body, maxBytes: 512)
        self.sound = sound
        self.windowID = windowID
        self.blockID = blockID
    }
}

/// Sink abstraction so `AimNotificationCenter` delivers through macOS
/// `UNUserNotificationCenter` inside `Aim.app` and through an in-memory spy in
/// unit tests without ever touching the OS notification daemon during `swift test`.
@MainActor
public protocol AimNotificationSink: AnyObject {
    func requestAuthorizationIfNeeded()
    func deliver(_ payload: AimNotificationPayload)
    func setDockBadge(_ label: String?)
}

/// Native macOS `UNUserNotificationCenter` sink (safe-guarded for `.app` bundles).
@MainActor
public final class MacOSNotificationSink: NSObject, AimNotificationSink, UNUserNotificationCenterDelegate {
    public var onSelectTarget: ((WindowID?, BlockID?) -> Void)?

    private let isBundledApp: Bool
    private var authorizationRequested = false

    public override init() {
        self.isBundledApp = Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier != nil
        super.init()
        if isBundledApp {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    public func requestAuthorizationIfNeeded() {
        guard isBundledApp, !authorizationRequested else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound, .badge]
        ) { _, _ in }
    }

    public func deliver(_ payload: AimNotificationPayload) {
        guard isBundledApp else { return }
        requestAuthorizationIfNeeded()

        let content = UNMutableNotificationContent()
        content.title = payload.title.isEmpty ? AimBrand.productName : payload.title
        if !payload.subtitle.isEmpty {
            content.subtitle = payload.subtitle
        }
        content.body = payload.body
        if payload.sound {
            content.sound = .default
        }
        var info: [String: String] = ["kind": payload.kind.rawValue]
        if let windowID = payload.windowID {
            info["window_id"] = windowID.rawValue
        }
        if let blockID = payload.blockID {
            info["block_id"] = blockID.rawValue
        }
        content.userInfo = info
        if let windowID = payload.windowID {
            content.threadIdentifier = windowID.rawValue
        }

        let request = UNNotificationRequest(
            identifier: payload.id,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    public func setDockBadge(_ label: String?) {
        guard isBundledApp else { return }
        NSApp.dockTile.badgeLabel = label
    }

    // Show banners even when Aim is active if a background tab/pane triggered it
    // (foreground-pane suppression is already decided by `AimNotificationCenter`).
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let winRaw = info["window_id"] as? String
        let blkRaw = info["block_id"] as? String
        Task { @MainActor [weak self] in
            self?.onSelectTarget?(
                winRaw.map(WindowID.init(rawValue:)),
                blkRaw.map(BlockID.init(rawValue:))
            )
        }
        completionHandler()
    }
}

/// Coordinates Aim's terminal (`OSC 9`/`777`) and agent-attention (`blocked`/`done`)
/// notifications, focus-aware suppression, deduplication, and Dock badge count.
@MainActor
public final class AimNotificationCenter {
    public var onSelectTarget: ((WindowID?, BlockID?) -> Void)?

    private let settings: AppSettings
    private let sink: any AimNotificationSink
    private var lastAttention: [BlockID: AgentAttentionState] = [:]
    private var lastCompletionSeq: [BlockID: UInt64] = [:]
    private var seededBlocks: Set<BlockID> = []
    private var unreadDoneBlocks: Set<BlockID> = []
    private var lastNotificationTime: [String: Date] = [:]
    private let now: () -> Date

    /// Minimum interval between repeated notifications for the same `(block, kind)`.
    private static let dedupCooldownSeconds: TimeInterval = 3.0

    public init(
        settings: AppSettings,
        sink: (any AimNotificationSink)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.settings = settings
        self.now = now
        if let sink {
            self.sink = sink
        } else {
            let macSink = MacOSNotificationSink()
            self.sink = macSink
            macSink.onSelectTarget = { [weak self] windowID, blockID in
                self?.onSelectTarget?(windowID, blockID)
            }
        }
    }

    public func requestAuthorizationIfNeeded() {
        guard settings.notificationsEnabled else { return }
        sink.requestAuthorizationIfNeeded()
    }

    /// Posts a sample notification (used by Settings "Send Test Notification").
    public func sendTestNotification() {
        sink.requestAuthorizationIfNeeded()
        sink.deliver(
            AimNotificationPayload(
                kind: .test,
                title: AimBrand.productName,
                subtitle: "Notifications Active",
                body: "You will be notified when agents finish tasks, need input, or emit OSC notifications.",
                sound: settings.notificationsSound
            )
        )
    }

    /// Marks any unread completion badge for `windowID` as read and refreshes the Dock badge.
    public func markWindowViewed(_ windowID: WindowID, in sessions: [Session]) {
        if let window = sessions.flatMap(\.windows).first(where: { $0.id == windowID }) {
            for bid in window.blocks.keys {
                unreadDoneBlocks.remove(bid)
            }
        }
        updateDockBadge(sessions: sessions)
    }

    /// Handles an `OSC 9` or `OSC 777` desktop notification emitted by a pane.
    public func handleOSCNotification(
        title: String,
        body: String,
        blockID: BlockID,
        sessions: [Session],
        isBlockActivelyFocused: Bool
    ) {
        guard settings.notificationsEnabled, settings.notificationsOnOsc else { return }
        guard !isBlockActivelyFocused || settings.notificationsWhenFocused else { return }
        guard allowAfterCooldown(key: "\(blockID.rawValue):osc") else { return }

        let context = locate(blockID: blockID, in: sessions)
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (context?.windowLabel ?? AimBrand.productName)
            : title
        let resolvedBody = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? resolvedTitle
            : body
        let subtitle = context.map { "\($0.sessionLabel) · \($0.windowLabel)" } ?? ""

        sink.deliver(
            AimNotificationPayload(
                kind: .osc,
                title: resolvedTitle,
                subtitle: subtitle,
                body: resolvedBody,
                sound: settings.notificationsSound,
                windowID: context?.windowID,
                blockID: blockID
            )
        )
    }

    /// Reconciles live session state from `nd7d`, emitting notifications on
    /// new `blocked` transitions and `working -> done` completions, and updating
    /// the Dock badge count.
    public func reconcile(
        sessions: [Session],
        activeWindowID: WindowID?,
        isAppKeyAndActive: Bool
    ) {
        var liveBlockIDs = Set<BlockID>()

        for session in sessions {
            for window in session.windows {
                let isWindowFocused = isAppKeyAndActive && activeWindowID == window.id
                for (blockID, block) in window.blocks {
                    liveBlockIDs.insert(blockID)

                    if isWindowFocused {
                        unreadDoneBlocks.remove(blockID)
                    }

                    // First observation of a block seeds baselines so attaching
                    // to an already-done session never triggers stale banners.
                    if !seededBlocks.contains(blockID) {
                        seededBlocks.insert(blockID)
                        lastAttention[blockID] = block.attentionState
                        lastCompletionSeq[blockID] = block.completionSeq
                        continue
                    }

                    let prevAttention = lastAttention[blockID] ?? .unknown
                    let prevCompletion = lastCompletionSeq[blockID] ?? 0
                    lastAttention[blockID] = block.attentionState
                    lastCompletionSeq[blockID] = block.completionSeq

                    let isBlockFocused = isWindowFocused
                        && (window.focusedBlock == blockID || window.blocks.count <= 1)
                    let programTitle = displayTitle(for: block, windowLabel: window.label)
                    let subtitle = "\(session.label) · \(window.label)"

                    if block.attentionState == .blocked && prevAttention != .blocked {
                        if settings.notificationsEnabled
                            && settings.notificationsOnBlocked
                            && (!isBlockFocused || settings.notificationsWhenFocused)
                            && allowAfterCooldown(key: "\(blockID.rawValue):blocked")
                        {
                            sink.deliver(
                                AimNotificationPayload(
                                    kind: .blocked,
                                    title: "\(programTitle) needs attention",
                                    subtitle: subtitle,
                                    body: "Waiting for your input or approval in \(abbreviateHomePath(block.workingDirectory)).",
                                    sound: settings.notificationsSound,
                                    windowID: window.id,
                                    blockID: blockID
                                )
                            )
                        }
                    } else if block.completionSeq > prevCompletion
                        && (block.attentionState == .done || prevAttention == .working)
                    {
                        if !isWindowFocused {
                            unreadDoneBlocks.insert(blockID)
                        }
                        if settings.notificationsEnabled
                            && settings.notificationsOnDone
                            && (!isBlockFocused || settings.notificationsWhenFocused)
                            && allowAfterCooldown(key: "\(blockID.rawValue):done")
                        {
                            sink.deliver(
                                AimNotificationPayload(
                                    kind: .done,
                                    title: "\(programTitle) finished",
                                    subtitle: subtitle,
                                    body: "Completed in \(abbreviateHomePath(block.workingDirectory)).",
                                    sound: settings.notificationsSound,
                                    windowID: window.id,
                                    blockID: blockID
                                )
                            )
                        }
                    }
                }
            }
        }

        // Prune closed blocks.
        seededBlocks = seededBlocks.intersection(liveBlockIDs)
        unreadDoneBlocks = unreadDoneBlocks.intersection(liveBlockIDs)
        lastAttention = lastAttention.filter { liveBlockIDs.contains($0.key) }
        lastCompletionSeq = lastCompletionSeq.filter { liveBlockIDs.contains($0.key) }

        updateDockBadge(sessions: sessions)
    }

    private func updateDockBadge(sessions: [Session]) {
        guard settings.notificationsEnabled && settings.notificationsDockBadge else {
            sink.setDockBadge(nil)
            return
        }
        var attentionCount = 0
        for session in sessions {
            for window in session.windows {
                for (blockID, block) in window.blocks {
                    if block.attentionState == .blocked || unreadDoneBlocks.contains(blockID) {
                        attentionCount += 1
                    }
                }
            }
        }
        sink.setDockBadge(attentionCount > 0 ? "\(attentionCount)" : nil)
    }

    private func allowAfterCooldown(key: String) -> Bool {
        let current = now()
        if let last = lastNotificationTime[key],
           current.timeIntervalSince(last) < Self.dedupCooldownSeconds
        {
            return false
        }
        lastNotificationTime[key] = current
        return true
    }

    private struct BlockLocation {
        let sessionLabel: String
        let windowID: WindowID
        let windowLabel: String
    }

    private func locate(blockID: BlockID, in sessions: [Session]) -> BlockLocation? {
        for session in sessions {
            for window in session.windows where window.blocks[blockID] != nil {
                return BlockLocation(
                    sessionLabel: session.label,
                    windowID: window.id,
                    windowLabel: window.label
                )
            }
        }
        return nil
    }

    private func displayTitle(for block: Block, windowLabel: String) -> String {
        switch block.program {
        case .claude: "Claude Code"
        case .antigravity: "Antigravity"
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .opencode: "OpenCode"
        default: windowLabel.isEmpty ? "Aim" : windowLabel
        }
    }
}

/// Strips control characters, collapses runs of whitespace, and trims/caps
/// untrusted terminal notification text to `maxBytes` UTF-8 bytes.
public func sanitizeNotificationText(_ raw: String, maxBytes: Int) -> String {
    var out = ""
    var pendingSpace = false
    for ch in raw {
        let isBlank = ch.unicodeScalars.allSatisfy {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }
        if isBlank {
            pendingSpace = !out.isEmpty
            continue
        }
        if pendingSpace {
            out.append(" ")
            pendingSpace = false
        }
        out.append(ch)
    }
    guard out.utf8.count > maxBytes else { return out }
    var capped = ""
    var used = 0
    for ch in out {
        let sz = String(ch).utf8.count
        guard used + sz <= maxBytes else { break }
        capped.append(ch)
        used += sz
    }
    return capped
}
