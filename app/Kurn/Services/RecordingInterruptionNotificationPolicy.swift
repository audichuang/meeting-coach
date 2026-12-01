//
//  RecordingInterruptionNotificationPolicy.swift
//  Kurn
//
//  Coordinator for the plain local notification (or, without notification permission,
//  the Live Activity banner) when a recording pauses involuntarily. `UNUserNotificationCenter`
//  itself lives in the thin `UserNotificationRecordingDelivery` adapter so every
//  decision here is unit-tested without system prompts.
//

import Foundation

enum RecordingNotificationAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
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
    static let notificationIdentifier = "recording.interrupted"

    private let delivery: any RecordingNotificationDelivering
    private var hasRequestedPermission = false
    /// Between an interruption beginning and recording resuming or stopping; re-read after the
    /// authorization await so an alert for an interruption that already ended is dropped.
    private var isInterrupted = false
    /// Tail of the delivery chain: posts and removes for the fixed identifier must complete in event order.
    private var deliveryTail: Task<Void, Never>?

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

    private func enqueue(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = deliveryTail
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        deliveryTail = task
        return task
    }

    /// Called once per transition into an involuntary pause (or a failed resume). Alerts only in the
    /// background (the foreground has the in-app pause banner, and foreground posts are silent and
    /// linger): the local notification when authorized (posting again replaces it under the fixed
    /// identifier), otherwise the Live Activity banner.
    @discardableResult
    func interruptionBegan(
        isEnabledInSettings: Bool,
        isInBackground: Bool,
        alertLiveActivity: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        isInterrupted = true
        return enqueue { @MainActor [weak self] in
            guard let self, isEnabledInSettings, isInBackground else { return }
            let authorization = await self.delivery.authorizationStatus()
            guard self.isInterrupted else { return }
            if authorization == .authorized {
                await self.delivery.post(
                    identifier: Self.notificationIdentifier,
                    body: NSLocalizedString(
                        "recorder.notification.interrupted",
                        comment: "Local notification when recording pauses involuntarily in the background"
                    )
                )
            } else {
                alertLiveActivity()
            }
        }
    }

    /// Recording resumed, stopped or was cancelled; removing a notification that isn't there is harmless.
    @discardableResult
    func interruptionEnded() -> Task<Void, Never> {
        isInterrupted = false
        return enqueue { @MainActor [delivery] in
            await delivery.remove(identifier: Self.notificationIdentifier)
        }
    }
}
