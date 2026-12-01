import CloudKit
import Foundation

struct LibraryCloudOperations: Sendable {
    let submit: @Sendable (CKDatabaseOperation) -> Void

    func save(_ record: CKRecord, options: LibraryTransferOptions) async throws {
        let operation = CKModifyRecordsOperation(recordsToSave: [record])
        operation.savePolicy = .allKeys
        configure(operation, options: options)
        operation.perRecordProgressBlock = { _, fraction in
            Task { @MainActor in options.progress(fraction) }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // The Swift result-block overlay translates CKError.partialFailure into success.
                // Use the original operation completion to retain the parent's CKErrorRetryAfterKey.
                operation.modifyRecordsCompletionBlock = { saved, _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if saved?.contains(where: { $0.recordID == record.recordID }) == true {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: CKError(.internalError))
                    }
                }
                submit(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    func fetch(_ id: CKRecord.ID, keys: [String], options: LibraryTransferOptions) async throws -> CKRecord? {
        let operation = CKFetchRecordsOperation(recordIDs: [id])
        operation.desiredKeys = keys
        configure(operation, options: options)
        operation.perRecordProgressBlock = { _, fraction in
            Task { @MainActor in options.progress(fraction) }
        }
        return try await withTaskCancellationHandler {
            return try await withCheckedThrowingContinuation { continuation in
                // As on save, keep the aggregate error intact for the retry decision.
                operation.fetchRecordsCompletionBlock = { records, error in
                    if let error {
                        let cloud = error as? CKError
                        let item = cloud?.partialErrorsByItemID?[id] as? CKError
                        if cloud?.code == .unknownItem || item?.code == .unknownItem {
                            continuation.resume(returning: nil)
                        } else {
                            continuation.resume(throwing: error)
                        }
                    } else if let record = records?[id] {
                        continuation.resume(returning: record)
                    } else {
                        continuation.resume(throwing: CKError(.internalError))
                    }
                }
                submit(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    private func configure(_ operation: CKDatabaseOperation, options: LibraryTransferOptions) {
        operation.configuration.qualityOfService = options.userInitiated ? .userInitiated : .utility
        operation.configuration.allowsCellularAccess = options.allowsCellular
    }
}
