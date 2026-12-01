import AVFoundation
import Foundation
import Testing
@testable import Kurn

@MainActor
struct PlaybackPositionTests {
    private func withStore(_ body: (PlaybackPositionStore) throws -> Void) throws {
        let name = "PlaybackPositionTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(PlaybackPositionStore(defaults: defaults))
    }

    @Test func persistsSeparateIDsAndClearsNearEndOrAtStart() throws {
        let name = "PlaybackPositionTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = UUID()
        let second = UUID()
        let store = PlaybackPositionStore(defaults: defaults)
        store.save(42, for: first)
        store.save(17, for: second)
        let reopened = PlaybackPositionStore(defaults: defaults)
        #expect(reopened.position(for: first, duration: 120) == 42)
        #expect(reopened.position(for: second, duration: 120) == 17)
        #expect(reopened.position(for: first, duration: 46) == 0)
        #expect(reopened.position(for: UUID(), duration: 120) == 0)

        var session = PlaybackPositionSession(id: first, store: reopened, duration: 120, now: 0)
        session.checkpoint(115, duration: 120, now: 1)
        #expect(reopened.position(for: first, duration: 120) == 0)
        #expect(reopened.position(for: second, duration: 120) == 17)
        session.checkpoint(45, duration: 120, now: 2, force: true)
        session.checkpoint(0, duration: 120, now: 3, force: true)
        #expect(reopened.position(for: first, duration: 120) == 0)
    }

    @Test func savesOnlyTheNewest200EntriesIncludingRecentlyUpdatedIDs() throws {
        try withStore { store in
            let ids = (0..<PlaybackPositionStore.capacity).map { _ in UUID() }
            for id in ids { store.save(10, for: id) }
            let oldest = try #require(ids.first)
            store.save(20, for: oldest)
            let new = UUID()
            store.save(30, for: new)
            #expect(store.position(for: oldest, duration: 100) == 20)
            #expect(store.position(for: ids[1], duration: 100) == 0)
            #expect(store.position(for: new, duration: 100) == 30)
            #expect(ids.dropFirst(2).allSatisfy { store.position(for: $0, duration: 100) == 10 })
        }
    }

    @Test func checkpointsUseWallClockAndFlushBeforeTheIntervalWhenForced() throws {
        try withStore { store in
            let id = UUID()
            var session = PlaybackPositionSession(id: id, store: store, duration: 120, now: 100)
            #expect(session.position == nil)
            session.checkpoint(12, duration: 120, now: 114.9)
            #expect(store.position(for: id, duration: 120) == 0)
            session.checkpoint(13, duration: 120, now: 115)
            #expect(store.position(for: id, duration: 120) == 13)
            session.checkpoint(15, duration: 120, now: 115.1)
            #expect(store.position(for: id, duration: 120) == 13)
            session.checkpoint(20, duration: 120, now: 116, force: true)
            #expect(store.position(for: id, duration: 120) == 20)
            session.finish()
            #expect(session.position == nil)
            #expect(store.position(for: id, duration: 120) == 0)
        }
    }

    @Test func doesNotResumeFromInvalidPositionsOrTheFinalFiveSeconds() {
        for position in [-1.0, 0, 115, 120, 150, .infinity, .nan] {
            #expect(PlaybackPositionStore.resumablePosition(position, duration: 120) == nil)
        }
        #expect(PlaybackPositionStore.resumablePosition(1, duration: .infinity) == nil)
        #expect(PlaybackPositionStore.resumablePosition(114.9, duration: 120) == 114.9)
    }
}

@MainActor
struct AudioPlayerResumeTests {
    private final class StubPlayer: AudioPlaybackPlayer {
        weak var delegate: (any AVAudioPlayerDelegate)?
        var currentTime: TimeInterval = 0
        let duration: TimeInterval = 120
        var rate: Float = 1
        func play() -> Bool { true }
        func pause() {}
        func stop() {}
    }

    @Test func pauseStopSwitchAndReloadPreserveTheRecordingIDAndLivePosition() async throws {
        let name = "AudioPlayerResumeTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PlaybackPositionStore(defaults: defaults)
        let first = UUID()
        let second = UUID()
        store.save(32, for: first)

        var hardware = StubPlayer()
        let player = AudioPlayerService(
            isRecordingActive: { false }, setPlaybackCategory: {}, setSessionActive: { _, _ in },
            positionStore: store, makePlayer: { _, _ in
                hardware = StubPlayer()
                return hardware
            }
        )
        defer { player.stop() }

        try await player.load(fileName: "synthetic-a.m4a", recordingID: first)
        #expect(!player.isPlaying)
        #expect(player.currentTime == 32)
        player.play()
        hardware.currentTime = 42
        player.pause()
        #expect(player.currentTime == 42)
        #expect(store.position(for: first, duration: 120) == 42)

        try await player.reload(enhanced: true, ifLoaded: "synthetic-a.m4a")
        #expect(player.currentTime == 42)
        #expect(!player.isPlaying)
        player.seek(to: 50)
        #expect(store.position(for: first, duration: 120) == 50)
        hardware.currentTime = 56

        try await player.load(fileName: "synthetic-b.m4a", recordingID: second)
        #expect(store.position(for: first, duration: 120) == 56)
        #expect(player.currentTime == 0)
        hardware.currentTime = 30
        player.stop()
        #expect(store.position(for: second, duration: 120) == 30)
        try await player.load(fileName: "synthetic-a.m4a", recordingID: first)
        #expect(player.currentTime == 56)
        #expect(!player.isPlaying)
        player.seek(to: 116)
        player.stop()
        try await player.load(fileName: "synthetic-a.m4a", recordingID: first)
        #expect(player.currentTime == 0)
    }
}
