import KurnCore
import Testing
@testable import Kurn

#if canImport(FluidAudio)
import FluidAudio

struct FluidAudioDiarizationRuntimeTests {
    @Test func selectedBatchPreservesExclusiveTurnsAndClusteringCalibration() {
        let defaults = OfflineDiarizerConfig.default
        for batch in FluidAudioSegmentationBatchSize.allCases {
            let config = FluidAudioPyannoteConfiguration.make(FluidAudioDiarizerConfiguration(
                speakerCount: 3, segmentationBatchSize: batch
            ))
            #expect(config.segmentation.batchSize == batch.rawValue)
            #expect(config.clustering.numSpeakers == 3)
            #expect(config.exposeChunkEmbeddings)
            #expect(config.segmentation.windowDurationSeconds == defaults.segmentation.windowDurationSeconds)
            #expect(config.segmentation.stepRatio == defaults.segmentation.stepRatio)
            #expect(config.embedding.batchSize == defaults.embedding.batchSize)
            #expect(config.exclusiveSegments)
            #expect(config.clustering.warmStartFa == 0.07)
            #expect(config.clustering.warmStartFb == 0.8)
        }
        let automatic = FluidAudioPyannoteConfiguration.make(FluidAudioDiarizerConfiguration())
        #expect(automatic.clustering.numSpeakers == nil)
        #expect(automatic.exclusiveSegments)
        #expect(automatic.clustering.warmStartFa == 0.07)
        #expect(automatic.clustering.warmStartFb == 0.8)
        #expect(automatic.segmentation.batchSize == 32)
        #expect(automatic.exposeChunkEmbeddings)
    }
}
#endif
