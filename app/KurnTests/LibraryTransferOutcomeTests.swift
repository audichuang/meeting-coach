import CloudKit
import Foundation
import Testing
@testable import Kurn

struct LibraryTransferOutcomeTests {
    @Test func classifiesConnectivityAccountAndAmbiguousWrites() {
        typealias Outcome = LibraryTransferOutcome
        for code in [CKError.Code.networkUnavailable, .networkFailure] {
            #expect(Outcome.classify(CKError(code), uploadSent: false) == .waitingForNetwork)
        }
        for code in [CKError.Code.notAuthenticated, .accountTemporarilyUnavailable] {
            #expect(Outcome.classify(CKError(code), uploadSent: true) == .waitingForAccount)
        }
        for code in [CKError.Code.serverResponseLost, .operationCancelled, .networkFailure] {
            #expect(Outcome.classify(CKError(code), uploadSent: true) == .unknownOutcome)
        }
        #expect(Outcome.classify(URLError(.timedOut), uploadSent: true) == .unknownOutcome)
        let lostResponse = CKError(.internalError, userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])
        #expect(Outcome.classify(lostResponse, uploadSent: true) == .unknownOutcome)
        #expect(Outcome.classify(URLError(.timedOut), uploadSent: false) == .retryLater)
        #expect(Outcome.classify(CKError(.assetFileNotFound), uploadSent: false) == .failed(.file))
        #expect(Outcome.classify(CocoaError(.fileReadNoPermission), uploadSent: false) == .failed(.file))
        #expect(Outcome.classify(nil, uploadSent: false) == .retryLater)
        #expect(Outcome.classify(nil, uploadSent: false, policyBlocked: true) == .waitingForNetwork)
    }

    @Test func backoffAdvancesAcrossPassesAndCapsServerDelay() {
        #expect((1...7).map { LibraryTransferOutcome.delay(attempt: $0, error: nil) } == [30, 120, 300, 900, 1800, 1800, 1800])
        let item = CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 999_999])
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["sample": item]])
        #expect(LibraryTransferOutcome.classify(partial, uploadSent: true) == .retryLater)
        #expect(LibraryTransferOutcome.delay(attempt: 1, error: partial) == 1800)
        #expect(LibraryTransferOutcome.classify(CKError(.quotaExceeded), uploadSent: true) == .failed(.quota))
    }
}
