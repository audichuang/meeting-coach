import CloudKit
import Testing
@testable import Kurn

struct LibraryCloudOperationsTests {
    private let id = CKRecord.ID(recordName: "sample")

    @Test func saveUsesUtilityAndForwardsProgress() async throws {
        let record = CKRecord(recordType: "LibraryFile", recordID: id)
        let operations = LibraryCloudOperations { operation in
            guard let save = operation as? CKModifyRecordsOperation else { Issue.record("Expected save"); return }
            #expect(save.configuration.qualityOfService == .utility)
            #expect(!save.configuration.allowsCellularAccess)
            #expect(save.recordsToSave?.first?.recordID == record.recordID)
            save.perRecordProgressBlock?(record, 0.3)
            save.modifyRecordsCompletionBlock?([record], nil, nil)
        }
        let (stream, receiver) = AsyncStream<Double>.makeStream()
        let options = LibraryTransferOptions(allowsCellular: false, userInitiated: false) { receiver.yield($0) }
        try await operations.save(record, options: options)
        var events = stream.makeAsyncIterator()
        #expect(await events.next() == 0.3)
    }

    @Test func fetchConfiguresPlaybackAndForwardsAssetProgress() async throws {
        let record = CKRecord(recordType: "LibraryFile", recordID: id)
        let operations = LibraryCloudOperations { operation in
            guard let fetch = operation as? CKFetchRecordsOperation else { Issue.record("Expected fetch"); return }
            #expect(fetch.configuration.qualityOfService == .userInitiated)
            #expect(fetch.configuration.allowsCellularAccess)
            #expect(fetch.desiredKeys == ["file"])
            fetch.perRecordProgressBlock?(record.recordID, 0.6)
            fetch.fetchRecordsCompletionBlock?([record.recordID: record], nil)
        }
        let (stream, receiver) = AsyncStream<Double>.makeStream()
        let options = LibraryTransferOptions(allowsCellular: true, userInitiated: true) { receiver.yield($0) }
        #expect(try await operations.fetch(id, keys: ["file"], options: options)?.recordID == id)
        var events = stream.makeAsyncIterator()
        #expect(await events.next() == 0.6)
    }

    @Test func metadataProbeOnlyTreatsUnknownItemAsMissing() async throws {
        let options = LibraryTransferOptions(allowsCellular: false, userInitiated: false) { _ in }
        for code in [CKError.Code.unknownItem, .networkFailure] {
            let operations = LibraryCloudOperations { operation in
                guard let fetch = operation as? CKFetchRecordsOperation else { Issue.record("Expected probe"); return }
                #expect(fetch.desiredKeys == [])
                fetch.fetchRecordsCompletionBlock?(nil, CKError(.partialFailure, userInfo: [
                    CKPartialErrorsByItemIDKey: [id: CKError(code)]
                ]))
            }
            do {
                let result = try await operations.fetch(id, keys: [], options: options)
                #expect(code == .unknownItem && result == nil)
            } catch let error as CKError {
                #expect(code == .networkFailure)
                #expect(LibraryTransferRetry.decision(for: error, attempt: 0) == .retry(after: 1, verifyUpload: true))
            }
        }
    }

    @Test func partialSaveDoesNotConfirmBackup() async {
        let record = CKRecord(recordType: "LibraryFile", recordID: id)
        let operations = LibraryCloudOperations { operation in
            guard let save = operation as? CKModifyRecordsOperation else { Issue.record("Expected save"); return }
            save.modifyRecordsCompletionBlock?(nil, nil, CKError(.partialFailure, userInfo: [
                CKPartialErrorsByItemIDKey: [id: CKError(.quotaExceeded)]
            ]))
        }
        do {
            try await operations.save(record, options: .init(allowsCellular: false, userInitiated: false) { _ in })
            Issue.record("Expected quota error")
        } catch {
            #expect(LibraryTransferRetry.decision(for: error, attempt: 0) == .quota)
        }
    }

    @Test func fetchPreservesParentRateLimit() async {
        let operations = LibraryCloudOperations { operation in
            guard let fetch = operation as? CKFetchRecordsOperation else { Issue.record("Expected fetch"); return }
            let busy = CKError(.zoneBusy)
            let parent = CKError(.partialFailure, userInfo: [
                CKErrorRetryAfterKey: 13, CKPartialErrorsByItemIDKey: [id: busy]
            ])
            fetch.fetchRecordsCompletionBlock?(nil, parent)
        }
        do {
            _ = try await operations.fetch(id, keys: [], options: .init(allowsCellular: false, userInitiated: false) { _ in })
            Issue.record("Expected rate limit")
        } catch {
            #expect(LibraryTransferRetry.decision(for: error, attempt: 0) == .retry(after: 13, verifyUpload: false))
        }
    }

    @Test func retryAfterAndPartialFailures() {
        typealias Retry = LibraryTransferRetry
        for code in [CKError.Code.serviceUnavailable, .requestRateLimited, .zoneBusy, .networkFailure, .networkUnavailable] {
            let error = CKError(code, userInfo: [CKErrorRetryAfterKey: 19])
            #expect(Retry.decision(for: error, attempt: 1) == .retry(after: 19, verifyUpload: [.networkFailure, .networkUnavailable].contains(code)))
        }
        func partial(_ errors: [CKError]) -> CKError {
            let items = Dictionary(uniqueKeysWithValues: errors.enumerated().map { (String($0.offset), $0.element) })
            return CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: items])
        }
        let busy = CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 21])
        #expect(Retry.decision(for: partial([busy, CKError(.networkFailure)]), attempt: 1) == .retry(after: 21, verifyUpload: true))
        #expect(Retry.decision(for: partial([busy, CKError(.quotaExceeded)]), attempt: 0) == .quota)
        #expect(Retry.decision(for: partial([busy, CKError(.permissionFailure)]), attempt: 0) == .stop)
        #expect(Retry.decision(for: CKError(.networkFailure), attempt: 20) == .retry(after: 30, verifyUpload: true))
    }
}
