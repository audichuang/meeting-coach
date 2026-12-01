import SwiftUI

/// Owns the high-frequency search field state separately from the meetings list,
/// so typing does not invalidate the list's transcript filter until the query
/// is applied. SwiftUI cancels the pending task when typing resumes.
struct MeetingListSearchField: ViewModifier {
    @Binding var appliedQuery: String
    @State private var draft = ""

    func body(content: Content) -> some View {
        content
            .searchable(
                text: $draft,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(NSLocalizedString("meetings.search", comment: "Search recordings…"))
            )
            .textInputAutocapitalization(.never)
            .task(id: draft) { [draft] in
                if !draft.isEmpty {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard !Task.isCancelled else { return }
                appliedQuery = draft
            }
    }
}
