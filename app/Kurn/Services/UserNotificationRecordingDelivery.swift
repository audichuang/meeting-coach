//
//  UserNotificationRecordingDelivery.swift
//  Kurn
//
//  Thin adapter over `UNUserNotificationCenter` for plain local recording
//  interruption notifications. Never requests time-sensitive entitlements and
//  suppresses system authorization prompts during unattended test runs.
//

import Foundation
import UserNotifications

struct UserNotificationRecordingDelivery: RecordingNotificationDelivering {
    private static var isUnattendedTestRun: Bool {
        let process = ProcessInfo.processInfo
        return process.environment["XCTestConfigurationFilePath"] != nil
            || process.arguments.contains { $0.hasPrefix("UI-Testing") }
    }

    func authorizationStatus() async -> RecordingNotificationAuthorization {
        guard !Self.isUnattendedTestRun else { return .denied }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        @unknown default:
            return .denied
        }
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        guard !Self.isUnattendedTestRun else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func requestAuthorizationIfNotDetermined() async {
        guard await authorizationStatus() == .notDetermined else { return }
        _ = await requestAuthorization()
    }

    func post(identifier: String, body: String) async {
        guard !Self.isUnattendedTestRun else { return }
        let content = UNMutableNotificationContent()
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    func remove(identifier: String) async {
        guard !Self.isUnattendedTestRun else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}
