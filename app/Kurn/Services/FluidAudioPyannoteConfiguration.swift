import KurnCore

#if canImport(FluidAudio)
import FluidAudio

enum FluidAudioPyannoteConfiguration {
    static func make(_ options: FluidAudioDiarizerConfiguration) -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default
        // Fusion divides words by turn duration. Overlapping turns would count the same audio twice.
        config.exclusiveSegments = true
        // Preserve the pre-0.18.8 VBx calibration used by the single-speaker rescue.
        config.clustering.warmStartFa = 0.07
        config.clustering.warmStartFb = 0.8
        config.clustering.numSpeakers = options.pinnedSpeakerCount
        config.segmentation.batchSize = options.segmentationBatchSize.rawValue
        config.exposeChunkEmbeddings = true
        return config
    }
}
#endif
