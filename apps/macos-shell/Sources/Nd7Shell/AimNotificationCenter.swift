import AppKit
import Foundation
import os
import UserNotifications

import Nd7CoreModel

/// A ready-to-deliver notification payload produced by Aim for terminal
/// `OSC 9`/`OSC 777` sequences, `nd7d` agent attention transitions, or F6
/// interactive permission approval requests.
public struct AimNotificationPayload: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case osc
        case bell
        case blocked
        case done
        case permissionRequest = "permission_request"
        case appUpdate = "app_update"
        case test
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let subtitle: String
    public let body: String
    public let sound: Bool
    public let soundName: String
    public let soundVolume: Double
    public let windowID: WindowID?
    public let blockID: BlockID?
    public let requestID: RequestID?
    public let categoryIdentifier: String?
    public let releaseNotesURL: URL?

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        title: String,
        subtitle: String = "",
        body: String,
        sound: Bool = true,
        soundName: String = AimConfig.Notifications.defaultSoundName,
        soundVolume: Double = AimConfig.Notifications.defaultSoundVolume,
        windowID: WindowID? = nil,
        blockID: BlockID? = nil,
        requestID: RequestID? = nil,
        categoryIdentifier: String? = nil,
        releaseNotesURL: URL? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = sanitizeNotificationText(title, maxBytes: 120)
        self.subtitle = sanitizeNotificationText(subtitle, maxBytes: 120)
        self.body = sanitizeNotificationText(body, maxBytes: 512)
        self.sound = sound
        self.soundName = soundName
        self.soundVolume = AimConfig.Notifications.clampVolume(soundVolume)
        self.windowID = windowID
        self.blockID = blockID
        self.requestID = requestID
        self.categoryIdentifier = categoryIdentifier
        self.releaseNotesURL = releaseNotesURL
    }
}

/// Sink abstraction so `AimNotificationCenter` delivers through macOS
/// `UNUserNotificationCenter` inside `Aim.app` and through an in-memory spy in
/// unit tests without ever touching the OS notification daemon during `swift test`.
@MainActor
public protocol AimNotificationSink: AnyObject {
    func requestAuthorizationIfNeeded()
    func deliver(_ payload: AimNotificationPayload)
    func removeDeliveredNotifications(identifiers: [String])
    func setDockBadge(_ label: String?)
}

public extension AimNotificationSink {
    func removeDeliveredNotifications(identifiers: [String]) {}
}

/// Plays configurable macOS notification sounds (`NSSound`) at a user-controlled
/// volume (since `UNNotificationSound` always plays at 100% of macOS Alert Volume).
@MainActor
public final class AimNotificationSoundPlayer {
    public static let shared = AimNotificationSoundPlayer()

    private var activeSound: NSSound?

    public init() {}

    /// Resolves a sound name (`"Tink"`, `"Pop"`, ..., `"default"`, `"none"`, or a
    /// custom audio file path like `~/Sounds/chime.wav`) into a fresh `NSSound`.
    public static func resolveSound(
        named rawName: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> NSSound? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower == "none" {
            return nil
        }
        if lower == "default" {
            // Fall back to a gentle built-in sound when playing with custom volume.
            return resolveSystemSound(named: AimConfig.Notifications.defaultSoundName, homeDirectory: homeDirectory)
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = trimmed.hasPrefix("~/")
                ? homeDirectory + String(trimmed.dropFirst())
                : trimmed
            return NSSound(contentsOfFile: expanded, byReference: true)
        }
        return resolveSystemSound(named: trimmed, homeDirectory: homeDirectory)
    }

    private static func resolveSystemSound(named name: String, homeDirectory: String) -> NSSound? {
        if let named = NSSound(named: NSSound.Name(name)) {
            return (named.copy() as? NSSound) ?? named
        }
        let searchDirs = [
            "/System/Library/Sounds",
            URL(fileURLWithPath: homeDirectory, isDirectory: true)
                .appendingPathComponent("Library/Sounds", isDirectory: true).path,
            "/Library/Sounds",
        ]
        for dir in searchDirs {
            for ext in ["aiff", "aif", "wav", "mp3", "m4a", "caf"] {
                let candidate = URL(fileURLWithPath: dir, isDirectory: true)
                    .appendingPathComponent("\(name).\(ext)").path
                if FileManager.default.isReadableFile(atPath: candidate),
                   let sound = NSSound(contentsOfFile: candidate, byReference: true)
                {
                    return sound
                }
            }
        }
        return nil
    }

    /// Plays `name` at `volume` (`0.0...1.0`), stopping any overlapping preview chime.
    @discardableResult
    public func play(name: String, volume: Double) -> Bool {
        let clamped = AimConfig.Notifications.clampVolume(volume)
        guard clamped > 0.001, let sound = Self.resolveSound(named: name) else {
            return false
        }
        activeSound?.stop()
        sound.volume = Float(clamped)
        activeSound = sound
        return sound.play()
    }
}

/// Native macOS `UNUserNotificationCenter` sink (safe-guarded for `.app` bundles).
@MainActor
public final class MacOSNotificationSink: NSObject, AimNotificationSink, UNUserNotificationCenterDelegate {
    public var onSelectTarget: ((WindowID?, BlockID?) -> Void)?
    public var onResolvePermission: ((RequestID, Bool, PermissionScope?) -> Void)?
    public var onInstallAppUpdate: (() -> Void)?
    public var onOpenReleaseNotes: ((URL) -> Void)?

    private let isBundledApp: Bool
    private var authorizationRequested = false
    private let logger = Logger(subsystem: "dev.nd7.aim", category: "notifications")
    private let soundPlayer: AimNotificationSoundPlayer

    public init(soundPlayer: AimNotificationSoundPlayer = .shared) {
        self.soundPlayer = soundPlayer
        self.isBundledApp = Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier != nil
        super.init()
        if isBundledApp {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            registerCategories(on: center)
        }
    }

    private func registerCategories(on center: UNUserNotificationCenter) {
        let allowOnce = UNNotificationAction(
            identifier: AimNotificationCenter.allowOnceActionID,
            title: "Allow Once",
            options: []
        )
        let openOnce = UNNotificationAction(
            identifier: AimNotificationCenter.allowOnceActionID,
            title: "Open Once",
            options: []
        )
        let allowSession = UNNotificationAction(
            identifier: AimNotificationCenter.allowSessionActionID,
            title: "Allow Session",
            options: []
        )
        let deny = UNNotificationAction(
            identifier: AimNotificationCenter.denyActionID,
            title: "Deny",
            options: [.destructive]
        )

        let generalPermission = UNNotificationCategory(
            identifier: AimNotificationCenter.permissionCategoryID,
            actions: [allowOnce, allowSession, deny],
            intentIdentifiers: [],
            options: []
        )
        let urlPermission = UNNotificationCategory(
            identifier: AimNotificationCenter.permissionURLCategoryID,
            actions: [openOnce, deny],
            intentIdentifiers: [],
            options: []
        )
        let installUpdate = UNNotificationAction(
            identifier: AimNotificationCenter.installUpdateActionID,
            title: "Install Update",
            options: [.foreground]
        )
        let viewReleaseNotes = UNNotificationAction(
            identifier: AimNotificationCenter.viewReleaseNotesActionID,
            title: "Release Notes",
            options: [.foreground]
        )
        let appUpdate = UNNotificationCategory(
            identifier: AimNotificationCenter.appUpdateCategoryID,
            actions: [installUpdate, viewReleaseNotes],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([generalPermission, urlPermission, appUpdate])
    }

    public func requestAuthorizationIfNeeded() {
        guard isBundledApp, !authorizationRequested else { return }
        authorizationRequested = true
        let logger = self.logger
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound, .badge]
        ) { granted, error in
            if let error {
                logger.error("UNUserNotificationCenter authorization error: \(error.localizedDescription, privacy: .public)")
            } else if !granted {
                logger.warning("macOS notifications not granted for Aim — check System Settings > Notifications > Aim")
            }
        }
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
        let wantsSound = payload.sound
            && payload.soundVolume > 0.001
            && payload.soundName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none"
        let useSystemDefaultSound = wantsSound
            && payload.soundName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "default"
            && payload.soundVolume >= 0.99
        if useSystemDefaultSound {
            content.sound = .default
        } else {
            // Leave `content.sound` nil so macOS doesn't blast its full-volume
            // system alert; play the user's chosen sound at `soundVolume` via NSSound.
            content.sound = nil
        }
        if let categoryIdentifier = payload.categoryIdentifier {
            content.categoryIdentifier = categoryIdentifier
        }
        var info: [String: String] = ["kind": payload.kind.rawValue]
        if let windowID = payload.windowID {
            info["window_id"] = windowID.rawValue
        }
        if let blockID = payload.blockID {
            info["block_id"] = blockID.rawValue
        }
        if let requestID = payload.requestID {
            info["request_id"] = requestID.rawValue
        }
        if let releaseNotesURL = payload.releaseNotesURL {
            info["release_notes_url"] = releaseNotesURL.absoluteString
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
        let logger = self.logger
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("Failed to deliver notification \(payload.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        if wantsSound && !useSystemDefaultSound {
            let soundName = payload.soundName
            let soundVolume = payload.soundVolume
            UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
                let allowed = Self.shouldPlayCustomSound(
                    authorizationStatus: settings.authorizationStatus,
                    soundSetting: settings.soundSetting
                )
                guard allowed else { return }
                Task { @MainActor [weak self] in
                    self?.soundPlayer.play(name: soundName, volume: soundVolume)
                }
            }
        }
    }

    nonisolated static func shouldPlayCustomSound(
        authorizationStatus: UNAuthorizationStatus,
        soundSetting: UNNotificationSetting
    ) -> Bool {
        (authorizationStatus == .authorized || authorizationStatus == .provisional)
            && soundSetting == .enabled
    }

    public func removeDeliveredNotifications(identifiers: [String]) {
        guard isBundledApp, !identifiers.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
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
        let reqRaw = info["request_id"] as? String
        let kindRaw = info["kind"] as? String
        let notesRaw = info["release_notes_url"] as? String
        let actionID = response.actionIdentifier

        if actionID == AimNotificationCenter.viewReleaseNotesActionID,
           let notesRaw,
           let url = URL(string: notesRaw)
        {
            Task { @MainActor [weak self] in
                self?.onOpenReleaseNotes?(url)
            }
        } else if actionID == AimNotificationCenter.installUpdateActionID
            || kindRaw == AimNotificationPayload.Kind.appUpdate.rawValue
        {
            Task { @MainActor [weak self] in
                self?.onInstallAppUpdate?()
            }
        } else if let reqRaw,
           actionID == AimNotificationCenter.allowOnceActionID
            || actionID == AimNotificationCenter.allowSessionActionID
            || actionID == AimNotificationCenter.denyActionID
        {
            let approved = actionID != AimNotificationCenter.denyActionID
            let scope: PermissionScope? = switch actionID {
            case AimNotificationCenter.allowOnceActionID: .once
            case AimNotificationCenter.allowSessionActionID: .session
            default: nil
            }
            let reqID = RequestID(rawValue: reqRaw)
            Task { @MainActor [weak self] in
                self?.onResolvePermission?(reqID, approved, scope)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.onSelectTarget?(
                    winRaw.map(WindowID.init(rawValue:)),
                    blkRaw.map(BlockID.init(rawValue:))
                )
            }
        }
        completionHandler()
    }
}

/// Coordinates Aim's terminal (`OSC 9`/`777`), agent-attention (`blocked`/`done`),
/// and F6 interactive permission notifications, focus-aware suppression,
/// deduplication, and Dock badge count.
@MainActor
public final class AimNotificationCenter {
    public nonisolated static let permissionCategoryID = "AIM_PERMISSION_REQUEST"
    public nonisolated static let permissionURLCategoryID = "AIM_PERMISSION_OPEN_URL"
    public nonisolated static let appUpdateCategoryID = "AIM_APP_UPDATE"
    public nonisolated static let allowOnceActionID = "AIM_ALLOW_ONCE"
    public nonisolated static let allowSessionActionID = "AIM_ALLOW_SESSION"
    public nonisolated static let denyActionID = "AIM_DENY"
    public nonisolated static let installUpdateActionID = "AIM_INSTALL_UPDATE"
    public nonisolated static let viewReleaseNotesActionID = "AIM_VIEW_RELEASE_NOTES"

    public var onSelectTarget: ((WindowID?, BlockID?) -> Void)?
    public var onResolvePermission: ((RequestID, Bool, PermissionScope?) -> Void)?
    public var onInstallAppUpdate: (() -> Void)?
    public var onOpenReleaseNotes: ((URL) -> Void)?

    private let settings: AppSettings
    private let sink: any AimNotificationSink
    private var lastAttention: [BlockID: AgentAttentionState] = [:]
    private var lastCompletionSeq: [BlockID: UInt64] = [:]
    private var seededBlocks: Set<BlockID> = []
    private var unreadDoneBlocks: Set<BlockID> = []
    public private(set) var mutedWindowIDs: Set<WindowID> = []
    public private(set) var manuallyUnreadWindowIDs: Set<WindowID> = []
    private var notifiedPermissionIDs: Set<RequestID> = []
    private var notifiedAppUpdateVersions: Set<String> = []
    private var activePendingPermissions: [(id: RequestID, blockID: BlockID)] = []
    private var pendingPermissionBlocks: Set<BlockID> = []
    private var lastNotificationTime: [String: Date] = [:]
    private var lastBellTime: [BlockID: Date] = [:]
    private let now: () -> Date

    var trackedCooldownCountForTesting: Int { lastNotificationTime.count }

    /// Minimum interval between repeated notifications for the same `(block, kind)`.
    private static let dedupCooldownSeconds: TimeInterval = 3.0
    /// Window during which a richer `OSC 9`/`777` payload upgrades an immediately
    /// preceding generic `BEL` banner in-place without re-chiming (e.g. `agy`
    /// emitting `\x07\x1b]9;Antigravity CLI needs tool confirmation\x07`).
    private static let bellUpgradeWindowSeconds: TimeInterval = 0.5

    private static func attentionNotificationID(for blockID: BlockID) -> String {
        "attention:\(blockID.rawValue)"
    }

    private static func doneNotificationID(for blockID: BlockID) -> String {
        "done:\(blockID.rawValue)"
    }

    private static func permissionNotificationID(for requestID: RequestID) -> String {
        "perm:\(requestID.rawValue)"
    }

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
            macSink.onResolvePermission = { [weak self] requestID, approved, scope in
                self?.onResolvePermission?(requestID, approved, scope)
            }
            macSink.onInstallAppUpdate = { [weak self] in
                self?.onInstallAppUpdate?()
            }
            macSink.onOpenReleaseNotes = { [weak self] url in
                self?.onOpenReleaseNotes?(url)
            }
        }
    }

    public func requestAuthorizationIfNeeded() {
        guard settings.notificationsEnabled else { return }
        sink.requestAuthorizationIfNeeded()
    }

    /// Resolves the configured sound name for a given notification kind.
    public func resolvedSoundName(for kind: AimNotificationPayload.Kind) -> String {
        switch kind {
        case .blocked, .permissionRequest, .bell:
            return settings.notificationsSoundBlocked ?? settings.notificationsSoundName
        case .done:
            return settings.notificationsSoundDone ?? settings.notificationsSoundName
        case .osc, .appUpdate, .test:
            return settings.notificationsSoundName
        }
    }

    /// Delivers a deduplicated native macOS notification when Sparkle discovers
    /// a newer Aim release, with "Install Update" and "Release Notes" actions.
    @discardableResult
    public func notifyAppUpdateAvailable(
        version: String,
        currentVersion: String,
        releaseNotesURL: URL? = nil
    ) -> Bool {
        guard settings.notificationsEnabled else { return false }
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, notifiedAppUpdateVersions.insert(trimmed).inserted else {
            return false
        }
        sink.requestAuthorizationIfNeeded()
        sink.deliver(
            AimNotificationPayload(
                id: "app-update:\(trimmed)",
                kind: .appUpdate,
                title: "\(AimBrand.productName) Update Available",
                subtitle: "v\(trimmed)",
                body: "\(AimBrand.productName) v\(trimmed) is ready to install (currently v\(currentVersion)).",
                sound: settings.notificationsSound,
                soundName: resolvedSoundName(for: .appUpdate),
                soundVolume: settings.notificationsSoundVolume,
                categoryIdentifier: Self.appUpdateCategoryID,
                releaseNotesURL: releaseNotesURL
            )
        )
        return true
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
                sound: settings.notificationsSound,
                soundName: resolvedSoundName(for: .test),
                soundVolume: settings.notificationsSoundVolume
            )
        )
    }

    /// Returns whether notifications (banners, sounds, Dock badge) are muted for `windowID`.
    public func isWindowMuted(_ windowID: WindowID) -> Bool {
        mutedWindowIDs.contains(windowID)
    }

    /// Toggles notification mute for `windowID` and refreshes the Dock badge.
    /// Returns the new muted state (`true` when muted).
    @discardableResult
    public func toggleMute(windowID: WindowID, in sessions: [Session]) -> Bool {
        let nowMuted: Bool
        if mutedWindowIDs.contains(windowID) {
            mutedWindowIDs.remove(windowID)
            nowMuted = false
        } else {
            mutedWindowIDs.insert(windowID)
            nowMuted = true
            if let window = sessions.flatMap(\.windows).first(where: { $0.id == windowID }) {
                var clearIDs: [String] = []
                for bid in window.blocks.keys {
                    clearIDs.append(Self.attentionNotificationID(for: bid))
                    clearIDs.append(Self.doneNotificationID(for: bid))
                }
                for entry in activePendingPermissions where window.blocks[entry.blockID] != nil {
                    clearIDs.append(Self.permissionNotificationID(for: entry.id))
                }
                if !clearIDs.isEmpty {
                    sink.removeDeliveredNotifications(identifiers: clearIDs)
                }
            }
        }
        updateDockBadge(sessions: sessions)
        return nowMuted
    }

    /// Explicitly marks `windowID` as unread so it surfaces in the Activity Inbox
    /// Done (Unread) section and contributes to the Dock badge until viewed again.
    public func markWindowUnread(_ windowID: WindowID, in sessions: [Session]) {
        manuallyUnreadWindowIDs.insert(windowID)
        updateDockBadge(sessions: sessions)
    }

    /// Returns all window IDs that currently have unread completions or were
    /// explicitly marked as unread.
    public func unreadWindowIDs(in sessions: [Session]) -> Set<WindowID> {
        var result = manuallyUnreadWindowIDs
        for session in sessions {
            for window in session.windows {
                if window.blocks.keys.contains(where: { unreadDoneBlocks.contains($0) }) {
                    result.insert(window.id)
                }
            }
        }
        return result
    }

    /// Marks any unread completion badge for `windowID` as read, clears stale
    /// delivered attention banners for that window, and refreshes the Dock badge.
    public func markWindowViewed(_ windowID: WindowID, in sessions: [Session]) {
        manuallyUnreadWindowIDs.remove(windowID)
        if let window = sessions.flatMap(\.windows).first(where: { $0.id == windowID }) {
            let clearIDs = window.blocks.keys.flatMap { bid in
                [Self.attentionNotificationID(for: bid), Self.doneNotificationID(for: bid)]
            }
            if !clearIDs.isEmpty {
                sink.removeDeliveredNotifications(identifiers: clearIDs)
            }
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

        let context = locate(blockID: blockID, in: sessions)
        if let windowID = context?.windowID, mutedWindowIDs.contains(windowID) {
            return
        }

        // If a generic BEL fired milliseconds earlier in the same burst (e.g.
        // `agy` sending `\x07\x1b]9;...`), silently upgrade the delivered banner
        // in-place with the richer OSC text instead of stacking a second chime.
        let upgradingBell: Bool
        if let bellAt = lastBellTime[blockID],
           now().timeIntervalSince(bellAt) <= Self.bellUpgradeWindowSeconds
        {
            upgradingBell = true
            lastBellTime.removeValue(forKey: blockID)
        } else {
            upgradingBell = false
            guard allowAfterCooldown(key: "\(blockID.rawValue):attention") else { return }
        }

        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (context?.windowLabel ?? AimBrand.productName)
            : title
        let resolvedBody = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? resolvedTitle
            : body
        let subtitle = context.map { "\($0.sessionLabel) · \($0.windowLabel)" } ?? ""

        sink.deliver(
            AimNotificationPayload(
                id: Self.attentionNotificationID(for: blockID),
                kind: .osc,
                title: resolvedTitle,
                subtitle: subtitle,
                body: resolvedBody,
                sound: upgradingBell ? false : settings.notificationsSound,
                soundName: resolvedSoundName(for: .osc),
                soundVolume: settings.notificationsSoundVolume,
                windowID: context?.windowID,
                blockID: blockID
            )
        )
    }

    /// Handles a terminal bell (`BEL`, `0x07`) emitted by a pane (used by
    /// Antigravity `agy` and other TUIs when prompting for permission or user
    /// input). Returns `true` when delivered as a macOS notification.
    @discardableResult
    public func handleBell(
        blockID: BlockID,
        sessions: [Session],
        isBlockActivelyFocused: Bool
    ) -> Bool {
        guard settings.notificationsEnabled
            && (settings.notificationsOnBlocked || settings.notificationsOnOsc)
        else { return false }
        guard !isBlockActivelyFocused || settings.notificationsWhenFocused else {
            return false
        }

        let context = locate(blockID: blockID, in: sessions)
        if let windowID = context?.windowID, mutedWindowIDs.contains(windowID) {
            return false
        }
        let block = sessions
            .flatMap(\.windows)
            .compactMap { $0.blocks[blockID] }
            .first

        // Ignore interactive shell-prompt bells (e.g., zsh/bash/fish tab-completion / backspace).
        if let block, block.program.isShell && block.isAtShellPrompt {
            return false
        }

        guard allowAfterCooldown(key: "\(blockID.rawValue):attention") else {
            return true
        }
        lastBellTime[blockID] = now()

        if !isBlockActivelyFocused {
            unreadDoneBlocks.insert(blockID)
            updateDockBadge(sessions: sessions)
        }

        let programTitle = block.map { displayTitle(for: $0, windowLabel: context?.windowLabel ?? "") }
            ?? (context?.windowLabel ?? AimBrand.productName)
        let subtitle = context.map { "\($0.sessionLabel) · \($0.windowLabel)" } ?? ""
        let location = block.map { abbreviateHomePath($0.workingDirectory) } ?? ""
        let body = location.isEmpty
            ? "Waiting for your approval or input."
            : "Waiting for your approval or input in \(location)."

        sink.deliver(
            AimNotificationPayload(
                id: Self.attentionNotificationID(for: blockID),
                kind: .bell,
                title: "\(programTitle) needs attention",
                subtitle: subtitle,
                body: body,
                sound: settings.notificationsSound,
                soundName: resolvedSoundName(for: .bell),
                soundVolume: settings.notificationsSoundVolume,
                windowID: context?.windowID,
                blockID: blockID
            )
        )
        return true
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
        var liveWindowIDs = Set<WindowID>()

        for session in sessions {
            for window in session.windows {
                liveWindowIDs.insert(window.id)
                let isWindowFocused = isAppKeyAndActive && activeWindowID == window.id
                let isWindowMuted = mutedWindowIDs.contains(window.id)
                if isWindowFocused {
                    manuallyUnreadWindowIDs.remove(window.id)
                }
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
                        if !isWindowMuted
                            && settings.notificationsEnabled
                            && settings.notificationsOnBlocked
                            && (!isBlockFocused || settings.notificationsWhenFocused)
                            && allowAfterCooldown(key: "\(blockID.rawValue):attention")
                        {
                            sink.deliver(
                                AimNotificationPayload(
                                    id: Self.attentionNotificationID(for: blockID),
                                    kind: .blocked,
                                    title: "\(programTitle) needs attention",
                                    subtitle: subtitle,
                                    body: "Waiting for your input or approval in \(abbreviateHomePath(block.workingDirectory)).",
                                    sound: settings.notificationsSound,
                                    soundName: resolvedSoundName(for: .blocked),
                                    soundVolume: settings.notificationsSoundVolume,
                                    windowID: window.id,
                                    blockID: blockID
                                )
                            )
                        }
                    } else if prevAttention == .blocked && block.attentionState != .blocked {
                        sink.removeDeliveredNotifications(
                            identifiers: [Self.attentionNotificationID(for: blockID)]
                        )
                    }

                    if block.completionSeq > prevCompletion
                        && block.attentionState == .done
                    {
                        if !isWindowFocused {
                            unreadDoneBlocks.insert(blockID)
                        }
                        if !isWindowMuted
                            && settings.notificationsEnabled
                            && settings.notificationsOnDone
                            && (!isBlockFocused || settings.notificationsWhenFocused)
                            && allowAfterCooldown(key: "\(blockID.rawValue):done")
                        {
                            sink.deliver(
                                AimNotificationPayload(
                                    id: Self.doneNotificationID(for: blockID),
                                    kind: .done,
                                    title: "\(programTitle) finished",
                                    subtitle: subtitle,
                                    body: "Completed in \(abbreviateHomePath(block.workingDirectory)).",
                                    sound: settings.notificationsSound,
                                    soundName: resolvedSoundName(for: .done),
                                    soundVolume: settings.notificationsSoundVolume,
                                    windowID: window.id,
                                    blockID: blockID
                                )
                            )
                        }
                    }
                }
            }
        }

        // Prune closed blocks & windows.
        seededBlocks = seededBlocks.intersection(liveBlockIDs)
        unreadDoneBlocks = unreadDoneBlocks.intersection(liveBlockIDs)
        mutedWindowIDs = mutedWindowIDs.intersection(liveWindowIDs)
        manuallyUnreadWindowIDs = manuallyUnreadWindowIDs.intersection(liveWindowIDs)
        lastAttention = lastAttention.filter { liveBlockIDs.contains($0.key) }
        lastCompletionSeq = lastCompletionSeq.filter { liveBlockIDs.contains($0.key) }
        lastBellTime = lastBellTime.filter { liveBlockIDs.contains($0.key) }
        let current = now()
        let liveBlockRawIDs = Set(liveBlockIDs.map(\.rawValue))
        lastNotificationTime = lastNotificationTime.filter { key, timestamp in
            guard current.timeIntervalSince(timestamp) < Self.dedupCooldownSeconds else {
                return false
            }
            if let colon = key.lastIndex(of: ":") {
                let blockRawID = String(key[..<colon])
                return liveBlockRawIDs.contains(blockRawID)
            }
            return true
        }

        updateDockBadge(sessions: sessions)
    }

    /// Reconciles live F6 pending permission requests, delivering interactive
    /// macOS notification banners (Allow Once / Allow Session / Deny) for newly
    /// arrived requests when Aim is unfocused or on another window, clearing
    /// stale delivered banners once resolved, and updating the Dock badge.
    public func reconcilePermissions(
        _ pending: [PermissionRequest],
        sessions: [Session],
        activeWindowID: WindowID?,
        isAppKeyAndActive: Bool
    ) {
        let activePending = pending.filter { $0.status == .pending }
        let liveIDs = Set(activePending.map(\.id))

        let resolvedIDs = notifiedPermissionIDs.subtracting(liveIDs)
        if !resolvedIDs.isEmpty {
            sink.removeDeliveredNotifications(
                identifiers: resolvedIDs.map { Self.permissionNotificationID(for: $0) }
            )
            notifiedPermissionIDs = notifiedPermissionIDs.intersection(liveIDs)
        }

        for request in activePending where !notifiedPermissionIDs.contains(request.id) {
            notifiedPermissionIDs.insert(request.id)

            let context = locate(blockID: request.blockID, in: sessions)
            if let windowID = context?.windowID, mutedWindowIDs.contains(windowID) {
                continue
            }
            let isWindowFocused = isAppKeyAndActive && activeWindowID == context?.windowID
            let isBlockFocused: Bool
            if isWindowFocused, let context,
               let window = sessions.flatMap(\.windows).first(where: { $0.id == context.windowID })
            {
                isBlockFocused = window.focusedBlock == request.blockID || window.blocks.count <= 1
            } else {
                isBlockFocused = false
            }

            guard settings.notificationsEnabled
                && settings.notificationsOnBlocked
                && (!isBlockFocused || settings.notificationsWhenFocused)
            else { continue }

            let (title, verifiedTarget, categoryID) = Self.formatPermissionSummary(request)
            let locSuffix = context.map { "\($0.sessionLabel) · \($0.windowLabel)" } ?? ""
            let subtitle = locSuffix.isEmpty ? verifiedTarget : "\(verifiedTarget) · \(locSuffix)"
            let body: String
            if request.reason.isEmpty {
                body = "Requested scope: \(Self.scopeLabel(request.requestedScope))."
            } else {
                body = "Agent reason (untrusted): \(request.reason)"
            }

            sink.deliver(
                AimNotificationPayload(
                    id: Self.permissionNotificationID(for: request.id),
                    kind: .permissionRequest,
                    title: title,
                    subtitle: subtitle,
                    body: body,
                    sound: settings.notificationsSound,
                    soundName: resolvedSoundName(for: .permissionRequest),
                    soundVolume: settings.notificationsSoundVolume,
                    windowID: context?.windowID,
                    blockID: request.blockID,
                    requestID: request.id,
                    categoryIdentifier: categoryID
                )
            )
        }

        activePendingPermissions = activePending.map { ($0.id, $0.blockID) }
        pendingPermissionBlocks = Set(activePending.map(\.blockID))
        updateDockBadge(sessions: sessions)
    }

    private static func formatPermissionSummary(
        _ request: PermissionRequest
    ) -> (title: String, target: String, categoryID: String) {
        switch request.kind {
        case let .writeAccess(path):
            let resolved = request.canonicalTarget.isEmpty ? path : request.canonicalTarget
            return (
                "Allow write access?",
                abbreviateHomePath(resolved),
                permissionCategoryID
            )
        case let .blockAccess(target, capabilities):
            let caps = capabilities.map(\.rawValue).sorted().joined(separator: ", ")
            let capsText = caps.isEmpty ? "access" : caps
            let shortTarget = String(target.rawValue.prefix(12))
            return (
                "Allow block \(capsText)?",
                "block:\(shortTarget)",
                permissionCategoryID
            )
        case let .openURL(url):
            let target = request.canonicalTarget.isEmpty ? url.absoluteString : request.canonicalTarget
            return (
                "Open URL in browser?",
                target,
                permissionURLCategoryID
            )
        }
    }

    private static func scopeLabel(_ scope: PermissionScope) -> String {
        switch scope {
        case .once:
            return "once"
        case let .ttl(seconds):
            let mins = max(1, Int((seconds / 60.0).rounded()))
            return "\(mins)m"
        case .session:
            return "session"
        }
    }

    /// Refreshes the Dock badge immediately (for example, when notification
    /// settings are toggled live in Settings).
    public func refreshDockBadge(sessions: [Session]) {
        updateDockBadge(sessions: sessions)
    }

    private func updateDockBadge(sessions: [Session]) {
        guard settings.notificationsEnabled && settings.notificationsDockBadge else {
            sink.setDockBadge(nil)
            return
        }
        var mutedBlockIDs: Set<BlockID> = []
        for session in sessions {
            for window in session.windows where mutedWindowIDs.contains(window.id) {
                for bid in window.blocks.keys {
                    mutedBlockIDs.insert(bid)
                }
            }
        }
        var attentionCount = activePendingPermissions.reduce(into: 0) { count, entry in
            if !mutedBlockIDs.contains(entry.blockID) {
                count += 1
            }
        }
        for session in sessions {
            for window in session.windows {
                if mutedWindowIDs.contains(window.id) {
                    continue
                }
                var countedInWindow = false
                for (blockID, block) in window.blocks {
                    if pendingPermissionBlocks.contains(blockID) {
                        continue
                    }
                    if block.attentionState == .blocked || unreadDoneBlocks.contains(blockID) {
                        attentionCount += 1
                        countedInWindow = true
                    }
                }
                if !countedInWindow && manuallyUnreadWindowIDs.contains(window.id) {
                    attentionCount += 1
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
