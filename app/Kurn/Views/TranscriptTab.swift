import KurnCore
import SwiftUI

/// Owns search, speaker filtering and explicit navigation; playback never
/// moves this scroll view unless the user asks it to.
struct TranscriptTab<Banners: View>: View {
    let meeting: Meeting
    let recordings: [Recording]
    let decoded: [[TranscriptSegment]]
    let player: AudioPlayerService
    let offsetFor: (Recording) -> TimeInterval
    let onSeek: (Recording, TimeInterval) -> Void
    let onRenameCommit: () -> Void
    var onDeletePhoto: ((MeetingPhoto) -> Void)?
    @Binding var citationTarget: UUID?
    @ViewBuilder let banners: () -> Banners

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedSpeaker: String?
    @State private var presentedPhoto: MeetingPhoto?
    @State private var showingSpeakerEditor = false
    @State private var query = ""
    @State private var appliedQuery = ""
    @State private var search = TranscriptSearch(segments: [], query: "", speaker: nil)
    @State private var selectedHit: UUID?
    @State private var navigation = TranscriptPlaybackNavigation()
    /// A task runs after a filter change has inserted the target into the list.
    @State private var pendingJump: UUID?

    var body: some View {
        let rows = makeRows(decoded: decoded)
        ScrollViewReader { proxy in
            VStack(spacing: 8) {
                speakerFilter(sortedSpeakers(spokenIn: decoded)) { speaker in
                    selectSpeaker(speaker, jumpToHit: true)
                }
                .padding(.horizontal, 20)
                if !appliedQuery.isEmpty {
                    TranscriptSearchControls(search: search, selection: selectedHit) {
                        selectedHit = $0
                        pendingJump = $0
                    }
                    .padding(.horizontal, 20)
                }
                ScrollView {
                    TranscriptRows(
                        rows: rows, speakers: meeting.speakers, navigation: navigation, selectedHit: selectedHit,
                        onSeek: onSeek, onShowPhoto: { presentedPhoto = $0 }, banners: banners
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.01) {
                    navigation.updateVisibleIDs($0)
                }
                .overlay(alignment: .bottom) {
                    TranscriptReturnButton(navigation: navigation) { id in
                        pendingJump = id
                        if !rows.contains(where: { $0.id == id }) { selectSpeaker(nil, jumpToHit: false) }
                    }
                }
                .task(id: citationTarget) {
                    guard let citationTarget else { return }
                    selectSpeaker(nil, jumpToHit: false)
                    pendingJump = citationTarget
                    self.citationTarget = nil
                }
                .task(id: pendingJump) {
                    guard let pendingJump else { return }
                    if reduceMotion {
                        proxy.scrollTo(pendingJump, anchor: .center)
                    } else {
                        withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(pendingJump, anchor: .center) }
                    }
                    self.pendingJump = nil
                }
            }
        }
        .padding(.top, 8)
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(NSLocalizedString("transcript.search", comment: "Search transcript"))
        )
        .textInputAutocapitalization(.never)
        .task(id: query) {
            if let settled = await TranscriptSearch.debouncedQuery(query) {
                appliedQuery = settled
            }
        }
        .onChange(of: appliedQuery) { _, _ in refreshSearch(jumpToHit: true) }
        .onChange(of: decoded) { _, _ in refreshSearch(jumpToHit: false) }
        .background {
            playbackTracker(decoded: decoded)
        }
        .sheet(item: $presentedPhoto) { photo in
            PhotoViewerView(photo: photo, onDelete: onDeletePhoto == nil ? nil : { onDeletePhoto?(photo) })
        }
    }

    @ViewBuilder
    private func playbackTracker(decoded: [[TranscriptSegment]]) -> some View {
        if let index = recordings.firstIndex(where: { $0.fileName == player.loadedFileName }) {
            let recording = recordings[index]
            ActiveSegmentTracker(
                player: player, fileName: recording.fileName,
                timeline: PlaybackTimeline(segments: decoded[index], highlightTimes: [], photoTimes: [], duration: recording.duration)
            ) { navigation.updatePosition($0) }
        } else {
            Color.clear.onAppear { navigation.updatePosition(.init(activeID: nil, anchorID: nil)) }
        }
    }

    private func selectSpeaker(_ speaker: String?, jumpToHit: Bool) {
        guard selectedSpeaker != speaker else { return }
        selectedSpeaker = speaker
        refreshSearch(jumpToHit: jumpToHit)
    }

    private func refreshSearch(jumpToHit: Bool) {
        let results = TranscriptSearch(segments: decoded, query: appliedQuery, speaker: selectedSpeaker)
        search = results
        if jumpToHit {
            selectedHit = results.ids.first
            pendingJump = selectedHit
        } else if selectedHit.map(results.ids.contains) != true {
            // A playback jump can clear the speaker filter without being
            // interrupted by a competing scroll to a search hit.
            selectedHit = results.ids.first
        }
    }

    private func makeRows(decoded: [[TranscriptSegment]]) -> [TranscriptDisplayRow] {
        zip(recordings, decoded).flatMap { recording, segments in
            let offset = offsetFor(recording)
            let highlights = recording.highlights
            let photos = recording.photos
            return segments.compactMap { segment -> TranscriptDisplayRow? in
                guard selectedSpeaker == nil || segment.speakerLabel == selectedSpeaker else { return nil }
                return TranscriptDisplayRow(
                    recording: recording, segment: segment, offset: offset, highlights: highlights, photos: photos
                )
            }
        }
    }

    /// Named speakers can outlive the transcript labels after re-transcription.
    private func sortedSpeakers(spokenIn segments: [[TranscriptSegment]]) -> [Speaker] {
        let spoken = Set(segments.joined().map(\.speakerLabel))
        return meeting.speakers
            .filter { spoken.contains($0.label) }
            .sorted { $0.label < $1.label }
    }

    @ViewBuilder
    private func speakerFilter(_ sortedSpeakers: [Speaker], onSelect: @escaping (String?) -> Void) -> some View {
        if !sortedSpeakers.isEmpty {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        FilterChip(title: NSLocalizedString("filter.all", comment: "All"),
                                   isSelected: selectedSpeaker == nil) { onSelect(nil) }
                        ForEach(sortedSpeakers) { speaker in
                            FilterChip(
                                title: speaker.displayName,
                                isSelected: selectedSpeaker == speaker.label,
                                tint: Color(hex: speaker.color)
                            ) {
                                onSelect(selectedSpeaker == speaker.label ? nil : speaker.label)
                            }
                        }
                    }
                }
                Button { showingSpeakerEditor = true } label: {
                    Label(NSLocalizedString("detail.speakers", comment: "Speakers"), systemImage: "person.2")
                        .font(Theme.footnoteEmphasized)
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("transcript.speakers")
            }
            .sheet(isPresented: $showingSpeakerEditor) {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(sortedSpeakers) { speaker in
                                SpeakerRow(speaker: speaker, onCommit: onRenameCommit)
                            }
                            Text(NSLocalizedString("detail.speakers.note", comment: "Auto-detected note"))
                                .font(.footnote).foregroundStyle(Theme.textTertiary)
                        }
                        .padding(20)
                    }
                    .background(Theme.background)
                    .navigationTitle(NSLocalizedString("detail.speakers", comment: "Speakers"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(NSLocalizedString("common.done", comment: "Done")) { showingSpeakerEditor = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }
}

/// Inline-editable speaker name with its color swatch.
private struct SpeakerRow: View {
    @Bindable var speaker: Speaker
    let onCommit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color(hex: speaker.color)).frame(width: 14, height: 14)
            TextField(speaker.label, text: $speaker.name).onSubmit(onCommit)
            Text(speaker.label).font(.caption2).foregroundStyle(Theme.textTertiary)
        }
        .kurnCard(padding: 12, cornerRadius: 12)
    }
}
