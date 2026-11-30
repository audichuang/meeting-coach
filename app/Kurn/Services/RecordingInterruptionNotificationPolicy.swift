//
//  RecordingInterruptionNotificationPolicy.swift
//  Kurn
//
//  Pure decision logic and coordinator for the plain local notification posted
//  when a recording pauses involuntarily in the background. `UNUserNotificationCenter`
//  itself lives in the thin `UserNotificationRecordingDelivery` adapter so every
//  decision here is unit-tested without system prompts.
//

import Foundation

enum RecordingNotificationAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
}

struct RecordingNotificationContent: Equatable, Sendable {
    let identifier: String
    let body: String
}

enum RecordingNotificationAction: Equatable, Sendable {
    case none
    case post(RecordingNotificationContent)
    case remove
}

/// Snapshot of recorder & app state evaluated by `RecordingNotificationPolicy`.
struct RecordingNotificationSnapshot: Equatable, Sendable {
    var state: AudioRecorderState
    var pauseReason: AudioRecorderPauseReason?
    var lastResumeOutcome: AudioRecorderResumeOutcome?
    var isInBackground: Bool
    var isEnabledInSettings: Bool
}

/// Decides when to post or remove the single local notification for an
/// involuntary background recording pause.
struct RecordingNotificationPolicy: Sendable {
    static let notificationIdentifier = "recording.interrupted"

    private(set) var hasActiveNotification = false

    private enum AlertChannel { case liveActivity, notification }

    /// Identity of the current interruption; bumped on each transition into an interruption.
    private var interruptionID = 0
    private var wasInterrupted = false
    /// The one alert (if any) already given for `interruptionID`, shared by both channels.
    private var alert: (interruption: Int, channel: AlertChannel)?

    private static func isInterruption(_ snapshot: RecordingNotificationSnapshot) -> Bool {
        guard snapshot.state == .paused else { return false }
        if snapshot.lastResumeOutcome?.didFail == true { return true }
        return snapshot.pauseReason?.isInvoluntary == true
    }

    /// Must run synchronously when the recorder state changes (not after an async hop) so a
    /// snapshot that is later superseded still counts toward interruption identity. Idempotent.
    mutating func observe(_ snapshot: RecordingNotificationSnapshot) {
        let interrupted = Self.isInterruption(snapshot)
        if interrupted && !wasInterrupted { interruptionID += 1 }
        wasInterrupted = interrupted
    }

    /// The single choice between the two channels: the Live Activity banner is only the
    /// fallback when the local notification cannot be delivered, once per interruption.
    mutating func shouldAlertLiveActivity(
        _ snapshot: RecordingNotificationSnapshot,
        authorization: RecordingNotificationAuthorization
    ) -> Bool {
        observe(snapshot)
        guard Self.isInterruption(snapshot), snapshot.isEnabledInSettings, snapshot.isInBackground,
              authorization != .authorized, alert?.interruption != interruptionID else { return false }
        alert = (interruptionID, .liveActivity)
        return true
    }

    mutating func evaluate(
        _ snapshot: RecordingNotificationSnapshot,
        authorization: RecordingNotificationAuthorization
    ) -> RecordingNotificationAction {
        observe(snapshot)
        switch snapshot.state {
        case .idle, .recording:
            guard hasActiveNotification else { return .none }
            hasActiveNotification = false
            return .remove

        case .paused:
            guard Self.isInterruption(snapshot) else { return .none }

            guard snapshot.isInBackground else {
                guard hasActiveNotification else { return .none }
                hasActiveNotification = false
                return .remove
            }

            guard snapshot.isEnabledInSettings, authorization == .authorized else {
                return .none
            }
            guard !hasActiveNotification else { return .none }
            // The other channel already alerted for this interruption.
            if let alert, alert.interruption == interruptionID, alert.channel != .notification { return .none }

            hasActiveNotification = true
            alert = (interruptionID, .notification)
            return .post(RecordingNotificationContent(
                identifier: Self.notificationIdentifier,
                body: NSLocalizedString(
                    "recorder.notification.interrupted",
                    comment: "Local notification when recording pauses involuntarily in the background"
                )
            ))
        }
    }
}

/// Thin boundary over `UNUserNotificationCenter` so tests drive the coordinator
/// with an in-memory spy.
protocol RecordingNotificationDelivering: Sendable {
    func authorizationStatus() async -> RecordingNotificationAuthorization
    @discardableResult func requestAuthorization() async -> Bool
    func post(identifier: String, body: String) async
    func remove(identifier: String) async
}

@MainActor
final class RecordingNotificationCoordinator {
    private var policy = RecordingNotificationPolicy()
    private let delivery: any RecordingNotificationDelivering
    private var hasRequestedPermission = false
    private var syncGeneration = 0

    init(delivery: any RecordingNotificationDelivering = UserNotificationRecordingDelivery()) {
        self.delivery = delivery
    }

    /// Requests notification authorization at most once per coordinator, without
    /// blocking the caller, and only when the user hasn't decided yet.
    func requestPermissionIfNeeded(isEnabled: Bool) {
        guard isEnabled, !hasRequestedPermission else { return }
        hasRequestedPermission = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            if await self.delivery.authorizationStatus() == .notDetermined {
                _ = await self.delivery.requestAuthorization()
            }
        }
    }

    /// Evaluates the notification policy for the latest recorder state and
    /// posts or removes the single notification asynchronously.
    func sync(_ snapshot: RecordingNotificationSnapshot, alertLiveActivity: (@MainActor () -> Void)? = nil) {
        syncGeneration += 1
        let generation = syncGeneration
        policy.observe(snapshot)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.syncNow(snapshot, generation: generation, alertLiveActivity: alertLiveActivity)
        }
    }

    /// Async entry point for deterministic tests.
    func syncNow(_ snapshot: RecordingNotificationSnapshot, alertLiveActivity: (@MainActor () -> Void)? = nil) async {
        syncGeneration += 1
        policy.observe(snapshot)
        await syncNow(snapshot, generation: syncGeneration, alertLiveActivity: alertLiveActivity)
    }

    private func syncNow(
        _ snapshot: RecordingNotificationSnapshot,
        generation: Int,
        alertLiveActivity: (@MainActor () -> Void)?
    ) async {
        let authorization: RecordingNotificationAuthorization
        if snapshot.state == .paused, snapshot.isInBackground, snapshot.isEnabledInSettings {
            authorization = await delivery.authorizationStatus()
        } else {
            authorization = .denied
        }
        guard syncGeneration == generation else { return }

        if policy.shouldAlertLiveActivity(snapshot, authorization: authorization) { alertLiveActivity?() }
        let action = policy.evaluate(snapshot, authorization: authorization)
        switch action {
        case .none:
            break
        case .post(let content):
            await delivery.post(identifier: content.identifier, body: content.body)
        case .remove:
            await delivery.remove(identifier: RecordingNotificationPolicy.notificationIdentifier)
        }
    }
}
