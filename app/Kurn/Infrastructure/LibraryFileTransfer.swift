import Foundation

struct LibraryTransferOptions: Sendable {
    let allowsCellular: Bool
    let userInitiated: Bool
    let progress: @MainActor @Sendable (Double) -> Void
}

enum LibraryFileState: Equatable, Sendable {
    case waitingToUpload, uploading(Double?), backedUp, notOnThisDevice, downloading(Double?), waitingForWiFi
    case waitingForNetwork, waitingForAccount, waitingToRetry
    case failed(reason: String, retryable: Bool)
}

enum LibraryFileActivity: Int, CaseIterable {
    // Most important first. A successful metadata import cannot hide a failed file.
    case failed, downloading, uploading, waitingToUpload, waitingForWiFi, waitingForNetwork, waitingForAccount, waitingToRetry

    init?(_ state: LibraryFileState) {
        switch state {
        case .failed: self = .failed
        case .downloading: self = .downloading
        case .uploading: self = .uploading
        case .waitingToUpload: self = .waitingToUpload
        case .waitingForWiFi: self = .waitingForWiFi
        case .notOnThisDevice: return nil
        case .waitingForNetwork: self = .waitingForNetwork
        case .waitingForAccount: self = .waitingForAccount
        case .waitingToRetry: self = .waitingToRetry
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
