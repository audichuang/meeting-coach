import CloudKit
import Foundation

enum LibraryTransferOutcome: Equatable {
    enum Failure: Equatable { case quota, file }
    case waitingForNetwork, waitingForAccount, unknownOutcome, retryLater
    case failed(Failure)

    static func classify(_ error: Error?, uploadSent: Bool, policyBlocked: Bool = false) -> Self {
        // A row can arrive before its asset. A cancelled submission can still have committed.
        let outcome = error.map { classifyError($0, uploadSent: uploadSent) } ?? .retryLater
        return policyBlocked && outcome == .retryLater ? .waitingForNetwork : outcome
    }

    private static func classifyError(_ error: Error, uploadSent: Bool) -> Self {
        if error is CancellationError { return uploadSent ? .unknownOutcome : .retryLater }
        if let url = error as? URLError { return transportOutcome(url, uploadSent: uploadSent) }
        guard let cloud = error as? CKError else { return .failed(.file) }
        switch cloud.code {
        case .partialFailure:
            let children = cloud.partialErrorsByItemID?.values.map { classifyError($0, uploadSent: uploadSent) } ?? []
            return [.unknownOutcome, .failed(.quota), .failed(.file), .waitingForAccount, .waitingForNetwork, .retryLater]
                .first(where: children.contains) ?? .retryLater
        case .notAuthenticated, .accountTemporarilyUnavailable: return .waitingForAccount
        case .networkUnavailable: return .waitingForNetwork
        case .networkFailure: return uploadSent ? .unknownOutcome : .waitingForNetwork
        case .serverResponseLost, .operationCancelled: return uploadSent ? .unknownOutcome : .retryLater
        case .quotaExceeded: return .failed(.quota)
        case .assetFileNotFound, .permissionFailure, .badContainer, .missingEntitlement, .invalidArguments,
             .badDatabase, .incompatibleVersion, .constraintViolation: return .failed(.file)
        default:
            if let underlying = cloud.userInfo[NSUnderlyingErrorKey] as? URLError {
                return transportOutcome(underlying, uploadSent: uploadSent)
            }
            return .retryLater
        }
    }

    private static func transportOutcome(_ error: URLError, uploadSent: Bool) -> Self {
        switch error.code {
        case .notConnectedToInternet: return .waitingForNetwork
        case .networkConnectionLost: return uploadSent ? .unknownOutcome : .waitingForNetwork
        case .timedOut, .cancelled: return uploadSent ? .unknownOutcome : .retryLater
        default: return .retryLater
        }
    }

    static func delay(attempt: Int, error: Error?) -> TimeInterval {
        let steps: [TimeInterval] = [30, 120, 300, 900, 1800]
        let backoff = steps[min(max(0, attempt - 1), steps.count - 1)]
        return min(1800, max(backoff, retryHint(error)))
    }

    private static func retryHint(_ error: Error?) -> TimeInterval {
        guard let cloud = error as? CKError else { return 0 }
        let seconds = cloud.retryAfterSeconds ?? (cloud.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue ?? 0
        return max(seconds, cloud.partialErrorsByItemID?.values.map { retryHint($0) }.max() ?? 0)
    }
}
