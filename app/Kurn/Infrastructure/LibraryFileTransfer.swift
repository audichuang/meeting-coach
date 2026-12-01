import CloudKit
import Foundation

struct LibraryTransferOptions: Sendable {
    let allowsCellular: Bool
    let userInitiated: Bool
    let progress: @MainActor @Sendable (Double) -> Void
}

enum LibraryFileState: Equatable, Sendable {
    case waitingToUpload, uploading(Double?), backedUp, notOnThisDevice, downloading(Double?), waitingForWiFi
    case failed(reason: String, retryable: Bool)
}

enum LibraryTransferRetry: Equatable {
    case retry(after: TimeInterval, verifyUpload: Bool)
    case quota, stop

    static func decision(for error: Error, attempt: Int) -> Self {
        let fallback = min(pow(2, Double(attempt)), 30)
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == URLError.timedOut.rawValue {
            return .retry(after: fallback, verifyUpload: true)
        }
        guard let cloud = error as? CKError else { return .stop }
        // The overlay can return nil for an integer-valued CKErrorRetryAfterKey.
        let hint = cloud.retryAfterSeconds ?? (cloud.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
        let delay = max(0, hint ?? fallback)
        switch cloud.code {
        case .partialFailure:
            let decisions = cloud.partialErrorsByItemID?.values.map { decision(for: $0, attempt: attempt) } ?? []
            if decisions.contains(.quota) { return .quota }
            guard !decisions.isEmpty, !decisions.contains(.stop) else { return .stop }
            var wait = hint ?? 0
            var verify = false
            for case let .retry(after, verifyUpload) in decisions {
                wait = max(wait, after)
                verify = verify || verifyUpload
            }
            return .retry(after: wait, verifyUpload: verify)
        case .quotaExceeded: return .quota
        case .networkFailure, .networkUnavailable:
            return .retry(after: delay, verifyUpload: true)
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return .retry(after: delay, verifyUpload: false)
        default: return .stop
        }
    }
}

enum LibraryFileActivity: Int, CaseIterable {
    // Most important first. A successful metadata import cannot hide a failed file.
    case failed, downloading, uploading, waitingToUpload, waitingForWiFi, notOnThisDevice

    init?(_ state: LibraryFileState) {
        switch state {
        case .failed: self = .failed
        case .downloading: self = .downloading
        case .uploading: self = .uploading
        case .waitingToUpload: self = .waitingToUpload
        case .waitingForWiFi: self = .waitingForWiFi
        case .notOnThisDevice: self = .notOnThisDevice
        case .backedUp: return nil
        }
    }

    static func summary(_ states: some Sequence<LibraryFileState>) -> (Self, Int)? {
        var counts: [Self: Int] = [:]
        for state in states {
            if let group = Self(state) { counts[group, default: 0] += 1 }
        }
        for group in allCases {
            if let count = counts[group] { return (group, count) }
        }
        return nil
    }
}
