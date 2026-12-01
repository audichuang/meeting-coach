#if DEBUG
import SwiftData
import SwiftUI
import Testing
@testable import Kurn

@MainActor
struct LibraryFilePreviewTests {
    @Test(arguments: ["network", "account", "retry-later", "queued", "wifi", "upload-start", "upload", "missing", "download-start", "download", "quota", "space", "backed-up"])
    func recordingAndBadgeRenderWithoutCloudKit(_ mode: String) throws {
        let context = ModelContext(TestModelContainer.make())
        let meeting = Meeting(title: "Sample")
        context.insert(meeting)
        let recording = Recording(meeting: meeting, fileName: "sample.m4a", duration: 7_200)
        context.insert(recording)
        let status = try #require(UITestLaunchOptions.fileSyncPreview(
            context: context, arguments: ["UI-Testing-Screenshots"], environment: ["KURN_DEBUG_FILE_SYNC": mode]
        ))
        #expect(status.fileSync == nil)
        let state = try #require(status.fileStates[recording.fileName])
        let content = VStack(alignment: .leading) {
            LibrarySyncBadge(status: status)
            RecordingSegmentRow(
                recording: recording, index: 0, player: AudioPlayerService(), transcription: nil,
                enhancement: PlaybackEnhancementViewModel(modelContext: context), pendingRetranscribe: .constant(nil),
                transferState: state, onRetryTransfer: {}, onTogglePlay: {}, onCancelTranscription: {},
                onStopTranscription: {}, onStartTranscription: {}, onRetryCaptureRecovery: {}
            )
        }
        .padding()
        .frame(width: 380)
        .background(.background)
        // Host UIKit-backed spinners too; ImageRenderer replaces those with a placeholder.
        let host = UIHostingController(rootView: content)
        let size = host.sizeThatFits(in: CGSize(width: 380, height: 1_000))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        host.safeAreaRegions = []
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            #expect(host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        let png = try #require(image.pngData())
        Attachment.record(png, named: "library-sync-\(mode).png")
    }
}
#endif
