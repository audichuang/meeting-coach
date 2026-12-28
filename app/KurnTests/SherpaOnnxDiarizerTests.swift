//
//  SherpaOnnxDiarizerTests.swift
//  KurnTests
//
//  Capture the input to the C stream without loading the ONNX models.
//  The public diarizer must still return a whole-clip turn on failure.
//

import Foundation
import KurnCore
import Testing
@testable import Kurn

struct SherpaOnnxDiarizerTests {

    @Test(arguments: [(16_000, 16_000), (44_100, 16_000), (48_000, 8_000)])
    func streamInputMatchesWholeClip(sourceRate: Int, modelRate: Int) async throws {
        try await tempFileTestLock.run {
            let url = try AudioFixtures.wav(
                segments: [(310, 0.5), (0, 0.25), (733, 0.5)], sampleRate: Double(sourceRate)
            )
            defer { try? FileManager.default.removeItem(at: url) }
            let expected = try VADAudioLoader.monoSamples(url: url, sampleRate: Double(modelRate))
            var actual: [Float] = []
            var sizes: [Int] = []
            try SherpaOnnxAudioInput.feed(url: url, sampleRate: Int32(modelRate)) { rate, buffer in
                #expect(rate == Int32(modelRate))
                sizes.append(buffer.count)
                actual.append(contentsOf: buffer)
            }
            #expect(sizes.count > 1)
            #expect(sizes.dropLast().allSatisfy { $0 == 4096 })
            #expect(sizes.last == expected.count % 4096)
            #expect(actual.count == expected.count)
            #expect(actual.elementsEqual(expected))
        }
    }

    @Test func unreadableInputThrowsBeforeEmittingSamples() {
        let url = URL(fileURLWithPath: "/missing-\(UUID().uuidString).wav")
        #expect(throws: (any Error).self) {
            try SherpaOnnxAudioInput.feed(url: url, sampleRate: 16_000) { _, _ in
                Issue.record("An unreadable file must not feed the stream")
            }
        }
    }

    @Test func unreadableFileFallsBackToSingleSpeaker() async {
        let url = URL(fileURLWithPath: "/does/not/exist/\(UUID().uuidString).wav")
        let turns = await SherpaOnnxDiarizer().diarize(url: url)
        #expect(turns.count == 1)
        #expect(turns.first?.speakerLabel == "Speaker 1")
    }

    @Test func fallbackTurnCoversTheWholeClip() async throws {
        let url = try AudioFixtures.wav(segments: [(0, 2.0)])
        defer { try? FileManager.default.removeItem(at: url) }

        let turns = await SherpaOnnxDiarizer().diarize(url: url)
        #expect(turns.count == 1)
        #expect(turns.first?.start == 0)
        #expect(turns.first?.end ?? 0 > 0)
    }

    // MARK: - processTimeout

    /// Deliberately more generous than `FluidAudioDiarizer`'s budget: that one
    /// assumes ANE acceleration, which this CPU-only ONNX Runtime engine has
    /// no equivalent guarantee for.
    @Test func processTimeoutHasAFloorAndACeiling() {
        #expect(SherpaOnnxDiarizer.processTimeout(forAudioDuration: 0) == 300)
        #expect(SherpaOnnxDiarizer.processTimeout(forAudioDuration: 10_000) == 3600)
    }

    @Test func processTimeoutScalesWithDuration() {
        let timeout = SherpaOnnxDiarizer.processTimeout(forAudioDuration: 600)
        #expect(timeout == 900) // 600 * 1.5, within the floor/ceiling
    }
}
