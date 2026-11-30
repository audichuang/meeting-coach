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

    mutating func evaluate(
        _ snapshot: RecordingNotificationSnapshot,
        authorization: RecordingNotificationAuthorization
    ) -> RecordingNotificationAction {
        switch snapshot.state {
        case .idle, .recording:
            guard hasActiveNotification else { return .none }
            hasActiveNotification = false
            return .remove

        case .paused:
            let shouldNotifyReason: Bool
            if snapshot.lastResumeOutcome?.didFail == true {
                shouldNotifyReason = true
            } else if let pauseReason = snapshot.pauseReason {
                shouldNotifyReason = pauseReason.isInvoluntary
            } else {
                shouldNotifyReason = false
            }

            guard shouldNotifyReason else { return .none }

            guard snapshot.isInBackground else {
                guard hasActiveNotification else { return .none }
                hasActiveNotification = false
                return .remove
            }

            guard snapshot.isEnabledInSettings, authorization == .authorized else {
                return .none
            }
            guard !hasActiveNotification else { return .none }

            hasActiveNotification = true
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
    /// Last authorization seen; the Live Activity update path is synchronous, so it reads this
    /// instead of awaiting. Unknown counts as not authorized (the activity then alerts).
    private(set) var lastKnownAuthorization: RecordingNotificationAuthorization = .denied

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
            await self.refreshAuthorization()
        }
    }

    func refreshAuthorization() async {
        lastKnownAuthorization = await delivery.authorizationStatus()
    }

    /// Evaluates the notification policy for the latest recorder state and
    /// posts or removes the single notification asynchronously.
    func sync(_ snapshot: RecordingNotificationSnapshot) {
        syncGeneration += 1
        let generation = syncGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.syncNow(snapshot, generation: generation)
        }
    }

    /// Async entry point for deterministic tests.
    func syncNow(_ snapshot: RecordingNotificationSnapshot) async {
        syncGeneration += 1
        await syncNow(snapshot, generation: syncGeneration)
    }

    private func syncNow(_ snapshot: RecordingNotificationSnapshot, generation: Int) async {
        let authorization: RecordingNotificationAuthorization
        if snapshot.state == .paused, snapshot.isInBackground, snapshot.isEnabledInSettings {
            authorization = await delivery.authorizationStatus()
            lastKnownAuthorization = authorization
        } else {
            authorization = .denied
        }
        guard syncGeneration == generation else { return }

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
