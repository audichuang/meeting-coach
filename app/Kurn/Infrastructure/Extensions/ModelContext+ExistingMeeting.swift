import Foundation
import SwiftData

extension ModelContext {
    func existingMeeting(id meetingID: UUID) -> Meeting? {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == meetingID })
        guard let meeting = try? fetch(descriptor).first, !meeting.isDeleted else {
            return nil
        }
        return meeting
    }
}
