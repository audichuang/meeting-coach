import KurnCore
import SwiftUI

struct ModelDownloadStatusLink: View {
    @Environment(ModelDownloadController.self) private var downloads: ModelDownloadController?

    let open: (ModelSet) -> Void

    var body: some View {
        if let downloads, let set = downloads.statusModel {
            Button { open(set) } label: {
                Text(downloads.statusLine(for: set))
                    .font(.footnote)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("meetings.modelDownloadStatus")
        }
    }
}
