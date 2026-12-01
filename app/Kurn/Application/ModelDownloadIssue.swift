import Foundation
import KurnCore

struct ModelDownloadIssue: Codable, Equatable {
    enum FailureKind: String, Codable { case interrupted, failed, repair, network }
    var kind: FailureKind
    var attempts = 0
    var retryAfter: Date?

    var status: SpeakerModelStatus {
        switch kind {
        case .interrupted: .interrupted
        case .repair: .needsRepair
        case .network, .failed: .failed
        }
    }

    static func failure(_ error: Error, verifying: Bool, attempts: Int, now: Date) -> Self {
        if case AppError.resourceUnavailable = error { return Self(kind: .failed) }
        if error is CancellationError { return Self(kind: .interrupted) }
        let url: URLError?
        switch error {
        case AppError.networkPolicyRestricted: url = URLError(.notConnectedToInternet)
        case AppError.networkError(let underlying): url = underlying
        default: url = error as? URLError
        }
        if url?.code == .cancelled { return Self(kind: .interrupted) }
        if let code = url?.code, [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                                   .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(code) {
            let delays: [TimeInterval] = [5, 30, 120]
            return Self(kind: .network, attempts: attempts + 1,
                        retryAfter: delays.indices.contains(attempts) ? now.addingTimeInterval(delays[attempts]) : nil)
        }
        return Self(kind: verifying ? .repair : .failed)
    }
}
