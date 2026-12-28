//
//  PlaybackEnhancementViewModel.swift
//  Kurn
//
//  Owns on-demand generation of the enhanced listening copies.
//
//  Per-recording state is keyed by `UUID`, following `TranscriptionCoordinator` —
//  two recordings can be rendering at once and neither may see the other's
//  progress or error. The renderer reports a weighted fraction across its neural
//  and DSP passes so a long recording never looks stuck in one opaque stage.
//

import Foundation
import KurnCore
import Observation
import SwiftData

protocol PlaybackEnhancementRendering: Sendable {
    func render(
        fileName: String,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> Int64
}

extension PlaybackEnhancementRenderer: PlaybackEnhancementRendering {}

@MainActor
@Observable
final class PlaybackEnhancementViewModel {

    private(set) var progressByID: [UUID: Double] = [:]
    /// Recordings whose last render failed, so the player can say so in its
    /// enhancement control instead of only in a one-off alert.
    private(set) var failedIDs: Set<UUID> = []
    /// Recordings whose switch to the other variant failed while the old player kept
    /// playing; the player says so until the user dismisses it.
    private(set) var swapFailedIDs: Set<UUID> = []
    var error: AppError?

    @ObservationIgnored var isErasingLibrary = false
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let modelContext: ModelContext
    private let renderer: any PlaybackEnhancementRendering
    let routerHasActiveSession: @MainActor () -> Bool

    init(
        modelContext: ModelContext,
        renderer: any PlaybackEnhancementRendering = PlaybackEnhancementRenderer(),
        routerHasActiveSession: @escaping @MainActor () -> Bool = { RecordingCommandRouter.shared.hasActiveSession }
    ) {
        self.modelContext = modelContext
        self.renderer = renderer
        self.routerHasActiveSession = routerHasActiveSession
    }

    func progress(for recording: Recording) -> Double? {
        progressByID[recording.id]
    }

    func hasFailed(_ recording: Recording) -> Bool {
        failedIDs.contains(recording.id)
    }

    func hasSwapFailed(_ recording: Recording) -> Bool {
        swapFailedIDs.contains(recording.id)
    }

    func setSwapFailed(_ failed: Bool, for recording: Recording) {
        if failed { swapFailedIDs.insert(recording.id) } else { swapFailedIDs.remove(recording.id) }
    }

    func isEnhancing(_ recording: Recording) -> Bool {
        tasks[recording.id] != nil
    }

    /// Whether playback can use the enhanced copy right now.
    func hasEnhancedAudio(_ recording: Recording) -> Bool {
        recording.hasEnhancedAudio(currentVersion: PlaybackEnhancementRenderer.currentVersion)
    }

    /// Render the enhanced copy unless it already exists at the current tuning.
    ///
    /// Safe to call repeatedly — the UI calls it whenever the user turns
    /// enhancement on for a recording, and re-entry is refused rather than
    /// queued.
    /// - Parameter onReady: run on success, so the caller can switch playback over
    ///   the moment the copy exists instead of making the user tap a second time.
    func ensureEnhancedAudio(for recording: Recording, onReady: (() -> Void)? = nil) {
        guard !isErasingLibrary, recording.isReadyForConsumption else { return }
        if hasEnhancedAudio(recording) {
            onReady?()
            return
        }
        // A second request must not announce readiness while the first render is
        // still writing its temporary file. Apart from switching playback too
        // early, that used to let a reconstructed detail screen race the render.
        guard tasks[recording.id] == nil else { return }
        // Never compete with a live recording for disk and CPU.
        guard !routerHasActiveSession() else { return }

        let id = recording.id
        let fileName = recording.fileName
        progressByID[id] = 0
        failedIDs.remove(id)
        // An hour-long render should yield CPU scheduling priority to the live
        // player and the UI that remain active while the copy is generated.
        tasks[id] = Task(priority: .utility) { [weak self] in
            let succeeded = await self?.run(recordingID: id, fileName: fileName) ?? false
            self?.tasks[id] = nil
            self?.progressByID.removeValue(forKey: id)
            if succeeded { onReady?() }
        }
    }

    func cancel(recordingIDs: Set<UUID>) {
        for id in recordingIDs { tasks[id]?.cancel() }
    }

    func cancelAll() {
        tasks.values.forEach { $0.cancel() }
    }

    func waitUntilIdle() async {
        while let task = tasks.values.first { await task.value }
    }

    /// Drop every enhanced copy and forget them on the rows that referenced them.
    /// Backs the storage-reclaim action; the copies regenerate on next use.
    func deleteAllEnhancedAudio() {
        AudioFileStore.deleteAllEnhancedAudio()
        let descriptor = FetchDescriptor<Recording>()
        guard let recordings = try? modelContext.fetch(descriptor) else { return }
        for recording in recordings where recording.enhancedAudioVersion != 0 {
            recording.clearEnhancedAudio()
        }
        if let failure = modelContext.saveOrError() { error = failure }
    }

    @discardableResult
    private func run(recordingID: UUID, fileName: String) async -> Bool {
        do {
            try Task.checkCancellation()
            let size = try await renderer.render(fileName: fileName) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.tasks[recordingID] != nil else { return }
                    let clamped = min(1, max(0, progress))
                    let percent = (clamped * 100).rounded() / 100
                    guard percent > (self.progressByID[recordingID] ?? 0) else { return }
                    self.progressByID[recordingID] = percent
                }
            }
            // A renderer can finish installing its copy while deletion cancels it.
            guard !Task.isCancelled, let recording = recording(id: recordingID) else {
                try? FileManager.default.removeItem(at: AudioFileStore.enhancedURL(fileName: fileName))
                return false
            }
            recording.enhancedAudioVersion = PlaybackEnhancementRenderer.currentVersion
            recording.enhancedFileSize = size
            if let failure = modelContext.saveOrError() { error = failure }
            return true
        } catch where error is CancellationError || Task.isCancelled {
            return false
        } catch let failure as AppError {
            error = failure
        } catch let failure {
            error = .audioError(failure.localizedDescription)
        }
        failedIDs.insert(recordingID)
        return false
    }

    private func recording(id: UUID) -> Recording? {
        var descriptor = FetchDescriptor<Recording>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }
}
