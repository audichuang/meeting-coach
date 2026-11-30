//
//  LiveActivityFreshnessTracker.swift
//  Kurn
//
//  Rate-limits Live Activity `staleDate` renewals to confirmed audio-write
//  progress. The Live Activity's `Text(..., style: .timer)` advances on its own
//  in SpringBoard even after a backgrounded process dies, so a renewal is only
//  emitted when `writtenOutputFrames` has strictly advanced since the last
//  renewal and at least `renewalInterval` (~30 s) has elapsed.
//

import Foundation

struct LiveActivityFreshnessTracker: Sendable {
    let renewalInterval: TimeInterval
    let staleInterval: TimeInterval
    private var lastRenewedFrames: Int64?
    private var lastRenewedAt: TimeInterval?

    init(
        renewalInterval: TimeInterval = RecordingActivityAttributes.freshnessRenewalInterval,
        staleInterval: TimeInterval = RecordingActivityAttributes.freshnessWindow
    ) {
        self.renewalInterval = max(0, renewalInterval)
        self.staleInterval = max(0, staleInterval)
    }

    mutating func reset(writtenFrames: Int64, now: TimeInterval) {
        lastRenewedFrames = writtenFrames
        lastRenewedAt = now
    }

    mutating func clear() {
        lastRenewedFrames = nil
        lastRenewedAt = nil
    }

    /// Returns a fresh `staleDate` (`wallNow + staleInterval`) when written
    /// output frames have strictly advanced since the last baseline/renewal and
    /// at least `renewalInterval` seconds have elapsed on the monotonic clock.
    mutating func nextStaleDate(
        writtenFrames: Int64,
        monotonicNow: TimeInterval,
        wallNow: Date
    ) -> Date? {
        guard let lastRenewedFrames, let lastRenewedAt else {
            reset(writtenFrames: writtenFrames, now: monotonicNow)
            return nil
        }
        if monotonicNow < lastRenewedAt {
            reset(writtenFrames: writtenFrames, now: monotonicNow)
            return nil
        }
        guard writtenFrames > lastRenewedFrames else { return nil }
        guard monotonicNow - lastRenewedAt >= renewalInterval else { return nil }
        self.lastRenewedFrames = writtenFrames
        self.lastRenewedAt = monotonicNow
        return wallNow.addingTimeInterval(staleInterval)
    }
}
