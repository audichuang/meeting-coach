import CloudKit
import Foundation

/// One CKAsset per immutable file name in the private database’s default zone.
struct CloudKitLibraryFileRemote: LibraryFileRemote {
    static let recordType = "LibraryFile"
    static let assetKey = "file"

    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }

    init(containerIdentifier: String = LibrarySync.containerIdentifier) {
        container = CKContainer(identifier: containerIdentifier)
    }

    func accountID() async -> String? {
        try? await container.userRecordID().recordName
    }

    private var operations: LibraryCloudOperations {
        LibraryCloudOperations { [database] in database.add($0) }
    }

    func upload(fileName: String, from url: URL, options: LibraryTransferOptions) async throws {
        let record = CKRecord(recordType: Self.recordType, recordID: CKRecord.ID(recordName: fileName))
        record[Self.assetKey] = CKAsset(fileURL: url)
        try await operations.save(record, options: options)
    }

    func exists(fileName: String, options: LibraryTransferOptions) async throws -> Bool {
        try await operations.fetch(.init(recordName: fileName), keys: [], options: options) != nil
    }

    func download(fileName: String, options: LibraryTransferOptions) async throws -> URL? {
        guard let record = try await operations.fetch(.init(recordName: fileName), keys: [Self.assetKey], options: options) else { return nil }
        guard let url = (record[Self.assetKey] as? CKAsset)?.fileURL else { throw CKError(.assetFileNotFound) }
        return url
    }

    func delete(fileNames: [String], canDeleteBatch: @MainActor @Sendable () async -> Bool = { true }) async -> Set<String> {
        await Self.delete(fileNames: fileNames, canDeleteBatch: canDeleteBatch) { ids in
            try await database.modifyRecords(saving: [], deleting: ids, atomically: false).deleteResults
        }
    }

    static func delete(
        fileNames: [String],
        canDeleteBatch: () async -> Bool = { true },
        modify: ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<Void, Error>]
    ) async -> Set<String> {
        var removed: Set<String> = []
        let limit = 200
        for start in stride(from: 0, to: fileNames.count, by: limit) {
            // Imports, network and account can change while an earlier batch runs.
            guard await canDeleteBatch() else { break }
            let ids = fileNames[start...].prefix(limit).map { CKRecord.ID(recordName: $0) }
            do {
                for (id, result) in try await modify(ids) {
                    switch result {
                    case .success:
                        removed.insert(id.recordName)
                    case .failure(let error as CKError) where error.code == .unknownItem:
                        removed.insert(id.recordName)
                    case .failure:
                        break
                    }
                }
            } catch {
                AppLog.persistence.atError.error("file sync: delete batch failed code=\(error.publicLogCode, privacy: .public)")
            }
        }
        return removed
    }
}
