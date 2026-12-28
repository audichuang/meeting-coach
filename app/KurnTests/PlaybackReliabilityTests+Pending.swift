import Foundation
import Testing
@testable import Kurn

extension PlaybackReliabilityTests {
    @Test(arguments: [true, false])
    func resumingOrSeekingTheLoadedRecordingSupersedesAPendingFetch(seek: Bool) async throws {
        let probe = SessionProbe(holdingNextActivation: true)
        let player = makePlayer()
        let current = Recording(fileName: "current.m4a", duration: 60)
        let other = Recording(fileName: "pending.m4a", duration: 60)
        try await player.load(fileName: current.fileName)
        #expect(player.play())
        let playback = try playback(player: player, fetch: { _ in try await probe.call(true) })
        let pending = try #require(playback.toggle(other))
        await probe.waitUntilHolding()
        playback.toggle(current)
        #expect(!player.isPlaying)
        #expect(!pending.isCancelled)
        #expect(playback.fetchingAudioFor == other.id)
        if seek { playback.seek(current, to: 0.5) } else { playback.toggle(current) }
        #expect(pending.isCancelled)
        #expect(playback.fetchingAudioFor == nil)
        await probe.release()
        await pending.value
        #expect(player.loadedFileName == current.fileName)
        #expect(player.isPlaying)
        playback.stop()
    }

    @Test func deletionStopsOnlyTheMatchingRecording() async throws {
        let probe = SessionProbe(holdingNextActivation: true)
        let player = makePlayer()
        let current = Recording(fileName: "current.m4a", duration: 60)
        let other = Recording(fileName: "pending.m4a", duration: 60)
        try await player.load(fileName: current.fileName)
        #expect(player.play())
        let playback = try playback(player: player, fetch: { _ in try await probe.call(true) })
        let pending = try #require(playback.toggle(other))
        await probe.waitUntilHolding()
        playback.stop(for: Recording(fileName: "third.m4a", duration: 60))
        #expect(!pending.isCancelled)
        #expect(player.isPlaying)
        playback.stop(for: other)
        #expect(pending.isCancelled)
        #expect(playback.fetchingAudioFor == nil)
        await probe.release()
        await pending.value
        #expect(player.loadedFileName == current.fileName)
        #expect(player.isPlaying)
        playback.stop(for: current)
        #expect(player.loadedFileName == nil)
    }
}
