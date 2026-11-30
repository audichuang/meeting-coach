//
//  RecordingActivityAttributes.swift
//  Kurn
//
//  Shared between the Kurn app target and KurnLiveActivityExtension so the two
//  sides of the Live Activity always agree on the same Codable shape —
//  ActivityKit requires an exact match to decode/render updates.
//

import ActivityKit
import Foundation

/// One serial queue for every Live Activity write in the process. The recorder's
/// controller and the Live Activity's own intent both mutate the same activity;
/// without a shared tail their `update`/`end` calls could reach ActivityKit out of order.
@MainActor
final class ActivityUpdateChain {
    static let shared = ActivityUpdateChain()
    private var tail: Task<Void, Never>?

    @discardableResult
    func enqueue(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        tail = task
        return task
    }

    /// Enqueues and waits, so a caller (an intent's `perform()`) can finish only
    /// after its write has actually been issued.
    func run(_ operation: @escaping @MainActor () async -> Void) async {
        await enqueue(operation).value
    }

    /// Takes `items` now, then runs `operation` on exactly that snapshot once the
    /// chain reaches it, so something created while it waits is never targeted.
    func run<T: Sendable>(on items: [T], _ operation: @escaping @MainActor ([T]) async -> Void) async {
        await enqueue { await operation(items) }.value
    }
}

struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var isPaused: Bool
        var elapsed: TimeInterval
        var referenceDate: Date
        var highlightCount: Int
    }

    /// How long a running recording Live Activity remains fresh without a
    /// verified frame-progress renewal. Past this point `context.isStale`
    /// becomes `true` and the widget stops its live timer.
    static let freshnessWindow: TimeInterval = 90

    /// Minimum spacing between frame-progress renewals sent to ActivityKit.
    static let freshnessRenewalInterval: TimeInterval = 30

    /// Freshness deadline for a given pause state. Paused activities already
    /// freeze their timer and receive no audio frames, so they carry no stale
    /// date; active recordings expire unless renewed as written frames advance.
    static func staleDate(isPaused: Bool, from now: Date = Date()) -> Date? {
        isPaused ? nil : now.addingTimeInterval(freshnessWindow)
    }

    var meetingTitle: String
}

extension RecordingActivityAttributes.ContentState {
    /// What the Live Activity shows once pause is toggled at `now`: pausing
    /// folds the running time into `elapsed` and freezes it; resuming restarts
    /// the timer from there. The Live Activity's own buttons apply it before
    /// the system can suspend the app, rather than waiting for the recorder's
    /// asynchronous update (see `RecordingControlIntent`).
    func togglingPause(at now: Date = Date()) -> Self {
        let elapsedNow = isPaused ? elapsed : elapsed + max(0, now.timeIntervalSince(referenceDate))
        return Self(isPaused: !isPaused, elapsed: elapsedNow, referenceDate: now, highlightCount: highlightCount)
    }
}
