//
//  PlaybackEnhancementNeuralPass.swift
//  Kurn
//
//  Decode directly into the neural stream so inference can begin without
//  materializing a 16 kHz PCM copy of the entire source.
//

import AudioToolbox
import KurnCore
import AVFoundation
import Foundation

extension PlaybackEnhancementRenderer {
    func renderNeuralMix(
        from sourceURL: URL,
        failure: AppError,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL? {
        onProgress?(0)
        try Task.checkCancellation()
        guard let latencyFrames = await enhancer.latencyFrames(at: Self.outputSampleRate),
              let streamID = await enhancer.beginStream() else {
            onProgress?(1)
            return nil
        }

        let wet16URL = Self.neuralTempURL(label: "wet16")
        let wet24URL = Self.neuralTempURL(label: "wet24")
        let mixedURL = Self.neuralTempURL(label: "mix24")
        var keepMixed = false
        defer {
            try? FileManager.default.removeItem(at: wet16URL)
            try? FileManager.default.removeItem(at: wet24URL)
            if !keepMixed { try? FileManager.default.removeItem(at: mixedURL) }
        }

        do {
            try await Self.decodeAndEnhancePCM(
                sourceURL,
                to: wet16URL,
                enhancer: enhancer,
                streamID: streamID,
                stage: NeuralStage(
                    failure: failure,
                    logLabel: "enhance.neural.inference",
                    onProgress: { onProgress?(0.75 * $0) }
                )
            )
            try await Self.decodePCM(
                wet16URL,
                to: wet24URL,
                sampleRate: Self.outputSampleRate,
                stage: NeuralStage(
                    failure: failure,
                    logLabel: "enhance.neural.resample",
                    onProgress: { onProgress?(0.75 + 0.05 * $0) }
                )
            )
            // Release wet16 before the 24 kHz mix grows to full length.
            try? FileManager.default.removeItem(at: wet16URL)
            try await mixPCM(
                dryURL: sourceURL,
                wetURL: wet24URL,
                to: mixedURL,
                latencyFrames: latencyFrames,
                stage: NeuralStage(
                    failure: failure,
                    logLabel: "enhance.neural.mix",
                    onProgress: { onProgress?(0.80 + 0.20 * $0) }
                )
            )
            keepMixed = true
            onProgress?(1)
            await enhancer.endStream(streamID)
            return mixedURL
        } catch {
            await enhancer.endStream(streamID)
            if error is CancellationError { throw error }
            try ResourceGuard.rethrowIfResourceFailure(error)
            AppLog.recorder.atError.error("enhance: neural pre-pass failed, using DSP only code=\(error.publicLogCode, privacy: .public) detail=\(error.localizedDescription, privacy: .private)")
            onProgress?(1)
            return nil
        }
    }

    private static func decodePCM(
        _ sourceURL: URL,
        to outputURL: URL,
        sampleRate: Double,
        stage: NeuralStage
    ) async throws {
        guard let format = OfflineAudioRenderer.monoFormat(sampleRate: sampleRate) else {
            throw stage.failure
        }
        var outputFile: AVAudioFile? = try makePCMFile(at: outputURL, sampleRate: sampleRate)
        let renderer = OfflineAudioRenderer(
            outputFormat: format,
            failure: stage.failure,
            logLabel: stage.logLabel
        )
        try await renderer.render(url: sourceURL, onProgress: stage.onProgress) { buffer in
            try Task.checkCancellation()
            try outputFile?.write(from: buffer)
        }
        outputFile = nil
    }

    private static func decodeAndEnhancePCM(
        _ inputURL: URL,
        to outputURL: URL,
        enhancer: any SpeechEnhancing,
        streamID: UUID,
        stage: NeuralStage
    ) async throws {
        guard let format = OfflineAudioRenderer.monoFormat(sampleRate: 16_000) else {
            throw stage.failure
        }
        let outputFile = try makePCMFile(at: outputURL, sampleRate: format.sampleRate)
        let renderer = OfflineAudioRenderer(
            outputFormat: format,
            failure: stage.failure,
            logLabel: stage.logLabel
        )

        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: renderer.maxFrames) else {
            throw stage.failure
        }

        // Retain one block so the last model call flushes its overlap even
        // when the decoder ends earlier than its sample-table estimate.
        var pending: [Float] = []
        try await renderer.render(url: inputURL, onProgress: stage.onProgress) { buffer in
            try Task.checkCancellation()
            guard let channel = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let next = Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
            if !pending.isEmpty {
                guard let enhanced = await enhancer.enhance(
                    samples: pending, streamID: streamID, isFinal: false
                ) else { throw NeuralPassError.inferenceFailed }
                try write(enhanced, to: outputFile, using: outputBuffer, failure: stage.failure)
            }
            pending = next
        }
        try Task.checkCancellation()
        guard !pending.isEmpty,
              let tail = await enhancer.enhance(samples: pending, streamID: streamID, isFinal: true)
        else { throw NeuralPassError.inferenceFailed }
        try write(tail, to: outputFile, using: outputBuffer, failure: stage.failure)
    }

    private func mixPCM(
        dryURL: URL,
        wetURL: URL,
        to outputURL: URL,
        latencyFrames: Int,
        stage: NeuralStage
    ) async throws {
        guard let format = OfflineAudioRenderer.monoFormat(
            sampleRate: Self.outputSampleRate
        ) else {
            throw stage.failure
        }
        let wetFile = try AVAudioFile(forReading: wetURL)
        wetFile.framePosition = min(AVAudioFramePosition(latencyFrames), wetFile.length)
        guard let wetBuffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: 4_096
        ) else {
            throw stage.failure
        }
        var outputFile: AVAudioFile? = try Self.makePCMFile(
            at: outputURL,
            sampleRate: Self.outputSampleRate
        )
        var mixed = [Float](repeating: 0, count: 4_096)
        var shortfall = 0
        let renderer = OfflineAudioRenderer(
            outputFormat: format,
            failure: stage.failure,
            logLabel: stage.logLabel
        )
        try await renderer.render(url: dryURL, onProgress: stage.onProgress) { dryBuffer in
            try Task.checkCancellation()
            let count = Int(dryBuffer.frameLength)
            guard count > 0,
                  let dry = dryBuffer.floatChannelData?[0],
                  let wet = wetBuffer.floatChannelData?[0] else {
                return
            }
            // The wet stream is the source decoded to 16 kHz, enhanced, and
            // resampled back up — three passes that each round their frame
            // count, so it can end a few frames before the dry does. Mixing
            // what exists and leaving the remainder dry costs an inaudible
            // tail; refusing the block throws away the whole neural pass and
            // silently reverts to DSP-only, which is a far worse trade for a
            // rounding difference.
            //
            // Reading only what remains is what makes that tolerance reachable:
            // `AVAudioFile.read` past the end throws (as a bare
            // `_GenericObjCError`) rather than returning zero frames, so asking
            // for a full block and inspecting `frameLength` afterwards would
            // never see the short read at all.
            let remaining = max(0, Int(wetFile.length - wetFile.framePosition))
            let wanted = min(count, remaining)
            if wanted > 0 {
                try wetFile.read(into: wetBuffer, frameCount: AVAudioFrameCount(wanted))
            } else {
                wetBuffer.frameLength = 0
            }
            let available = min(count, Int(wetBuffer.frameLength))
            shortfall += count - available
            if available > 0 {
                mixed.withUnsafeMutableBufferPointer { mixedPointer in
                    PlaybackMix.mixAligned(
                        dry: UnsafePointer(dry),
                        wet: UnsafePointer(wet),
                        output: mixedPointer.baseAddress!,
                        count: available,
                        wetMix: tuning.wetMix
                    )
                }
                mixed.withUnsafeBufferPointer { mixedPointer in
                    dry.update(from: mixedPointer.baseAddress!, count: available)
                }
            }
            try outputFile?.write(from: dryBuffer)
        }
        outputFile = nil
        if shortfall > 0 {
            let seconds = Double(shortfall) / Self.outputSampleRate
            AppLog.recorder.atNotice.notice("enhance: wet stream ended \(shortfall, privacy: .public) frames (\(seconds, privacy: .public)s) early; that tail is dry")
        }
    }

    private static func makePCMFile(at url: URL, sampleRate: Double) throws -> AVAudioFile {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        return try AVAudioFile(forWriting: url, settings: settings)
    }

    private static func write(
        _ samples: [Float],
        to outputFile: AVAudioFile,
        using buffer: AVAudioPCMBuffer,
        failure: AppError
    ) throws {
        guard !samples.isEmpty else { return }
        guard let channel = buffer.floatChannelData?[0] else { throw failure }
        let capacity = Int(buffer.frameCapacity)
        try samples.withUnsafeBufferPointer { source in
            // A final model block can also contain the prior block's overlap.
            // Split it if needed instead of allocating a larger output buffer.
            for start in stride(from: 0, to: source.count, by: capacity) {
                let count = min(capacity, source.count - start)
                channel.update(from: source.baseAddress!.advanced(by: start), count: count)
                buffer.frameLength = AVAudioFrameCount(count)
                try outputFile.write(from: buffer)
            }
        }
    }

    private static func neuralTempURL(label: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("kurn_enh_\(label)_\(UUID().uuidString).caf")
    }
}

private enum NeuralPassError: Error {
    case inferenceFailed
}

private struct NeuralStage {
    let failure: AppError
    let logLabel: String
    let onProgress: (@Sendable (Double) -> Void)?
}
