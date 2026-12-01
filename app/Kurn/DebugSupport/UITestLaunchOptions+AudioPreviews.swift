#if DEBUG
import AVFoundation
import KurnCore
import SwiftData

extension UITestLaunchOptions {
    @MainActor
    private static var isScreenshotLaunch: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-Testing-Screenshots")
    }

    @MainActor
    static var transcriptionAudioPreview: (@MainActor (Recording) async throws -> Void)? {
        guard isScreenshotLaunch else { return nil }
        switch ProcessInfo.processInfo.environment["KURN_DEBUG_TRANSCRIPTION_AUDIO"] {
        case "missing":
            return { _ in throw RecordingAudioFetch.unavailableError(state: .notOnThisDevice) }
        case "downloading":
            return { _ in try await Task.sleep(for: .seconds(3_600)) }
        default:
            return nil
        }
    }

    @MainActor
    static func seedAudioPreviews(context: ModelContext) {
        if transcriptionAudioPreview != nil {
            let meeting = Meeting(title: "Audio download preview")
            context.insert(meeting)
            context.insert(Recording(
                meeting: meeting, fileName: AudioFileStore.fileName(meetingID: meeting.id),
                duration: 60, transcriptionStatus: .failed
            ))
        }
        if playbackRefusedMode == "swap", let recordings = try? context.fetch(FetchDescriptor<Recording>()),
           (try? AudioFileStore.ensureEnhancedDirectory()) != nil {
            for recording in recordings {
                let destination = AudioFileStore.enhancedURL(fileName: recording.fileName)
                if (try? FileManager.default.copyItem(at: recording.fileURL, to: destination)) != nil {
                    recording.enhancedAudioVersion = PlaybackEnhancementRenderer.currentVersion
                }
            }
        }
        if compactionPreviewRequested {
            let meeting = Meeting(title: "Audio compaction preview")
            context.insert(meeting)
            context.insert(Recording(
                meeting: meeting, fileName: AudioFileStore.fileName(meetingID: meeting.id),
                duration: 7200, transcriptionStatus: .done,
                fileSize: AudioQuality.high.approximateBytesPerHour * 8
            ))
        }
    }

    @MainActor
    private static var compactionPreviewRequested: Bool {
        isScreenshotLaunch && ProcessInfo.processInfo.environment["KURN_DEBUG_COMPACTION_RUNNING"] == "1"
    }

    @MainActor
    private static var playbackRefusedMode: String? {
        isScreenshotLaunch ? ProcessInfo.processInfo.environment["KURN_DEBUG_PLAY_REFUSED"] : nil
    }

    @MainActor
    static func playbackPreview() -> AudioPlayerService? {
        guard let mode = playbackRefusedMode, ["1", "swap"].contains(mode) else { return nil }
        return AudioPlayerService(
            setPlaybackCategory: {},
            setSessionActive: { _, _ in },
            makePlayer: { url, _ in
                PreviewPlaybackPlayer(playSucceeds: mode == "swap" && url.deletingLastPathComponent().path != AudioFileStore.enhancedDirectoryPath.path)
            }
        )
    }

    @MainActor
    static func compactionPreview(context: ModelContext, targetBitRate: Int) -> RecordingCompactionViewModel? {
        guard compactionPreviewRequested else { return nil }
        // The synthetic file never reaches the real encoder.
        let preview = RecordingCompactionViewModel(modelContext: context, compactFile: { _, _ in
            try await Task.sleep(for: .seconds(3_600))
            return 0
        })
        preview.start(targetBitRate: targetBitRate)
        return preview
    }
}

private final class PreviewPlaybackPlayer: AudioPlaybackPlayer {
    let playSucceeds: Bool
    init(playSucceeds: Bool) { self.playSucceeds = playSucceeds }
    weak var delegate: (any AVAudioPlayerDelegate)?
    var currentTime: TimeInterval = 0
    let duration: TimeInterval = 60
    var rate: Float = 1
    func play() -> Bool { playSucceeds }
    func pause() {}
    func stop() {}
}
#endif
