import CloudKit
import Testing
@testable import Kurn

struct LibraryCloudOperationsTests {
    private let id = CKRecord.ID(recordName: "sample")

    @Test func bulkDeleteContinuesPastAFailedBatchAndMergesPerRecordResults() async {
        let names = (0..<405).map { "file-\($0)" }
        var batches: [[String]] = []
        let removed = await CloudKitLibraryFileRemote.delete(fileNames: names) { ids in
            batches.append(ids.map(\.recordName))
            if batches.count == 2 { throw CKError(.networkFailure) }
            var results: [CKRecord.ID: Result<Void, Error>] = [:]
            for id in ids {
                switch id.recordName {
                case "file-400": results[id] = .failure(CKError(.unknownItem))
                case "file-401": results[id] = .failure(CKError(.permissionFailure))
                default: results[id] = .success(())
                }
            }
            return results
        }
        #expect(batches.map(\.count) == [200, 200, 5])
        #expect(batches.flatMap { $0 } == names)
        #expect(removed == Set(names.prefix(200)).union(["file-400", "file-402", "file-403", "file-404"]))
    }

    @Test func accountChangeBetweenBatchesStopsFurtherDeletes() async {
        let names = (0..<201).map { "file-\($0)" }
        var sameAccount = true
        let removed = await CloudKitLibraryFileRemote.delete(fileNames: names, canDeleteBatch: { sameAccount }, modify: { ids in
            #expect(sameAccount)
            sameAccount = false
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, .success(())) })
        })
        #expect(removed == Set(names.prefix(200)))
    }

    @Test func emptyDeleteDoesNotSubmitAnOperation() async {
        let removed = await CloudKitLibraryFileRemote.delete(fileNames: []) { _ in
            Issue.record("Unexpected empty request")
            return [:]
        }
        #expect(removed.isEmpty)
    }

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
                #expect(LibraryTransferOutcome.classify(error, uploadSent: false) == .retryLater)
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
            #expect(LibraryTransferOutcome.classify(error, uploadSent: true) == .failed(.quota))
        }
    }

    @Test func fetchPreservesParentRateLimit() async {
        let operations = LibraryCloudOperations { operation in
            guard let fetch = operation as? CKFetchRecordsOperation else { Issue.record("Expected fetch"); return }
            let busy = CKError(.zoneBusy)
            let parent = CKError(.partialFailure, userInfo: [
                CKErrorRetryAfterKey: 130, CKPartialErrorsByItemIDKey: [id: busy]
            ])
            fetch.fetchRecordsCompletionBlock?(nil, parent)
        }
        do {
            _ = try await operations.fetch(id, keys: [], options: .init(allowsCellular: false, userInitiated: false) { _ in })
            Issue.record("Expected rate limit")
        } catch {
            #expect(LibraryTransferOutcome.delay(attempt: 1, error: error) == 130)
        }
    }

}
