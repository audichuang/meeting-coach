import Foundation
import KurnCore

#if canImport(FluidAudio)
import FluidAudio
#endif

enum FluidAudioDiarizationModelRuntime {
    static var nemotronDirectory: URL {
        ModelStore.modelsDirectory.appendingPathComponent(FluidAudioDiarizationModel.nemotron3.folderName)
    }

    static func isInstalled(_ model: FluidAudioDiarizationModel) -> Bool {
        #if canImport(FluidAudio)
        switch model {
        case .pyannote:
            return PyannoteDiarizationCache.isInstalled(pyannoteCacheManifest)
        case .nemotron3:
            let config = Nemotron3Config.fast32
            let directory = nemotronDirectory
            let manifest = directory.appendingPathComponent(config.hubSubdirectory)
                .appendingPathComponent(config.modelFileName).appendingPathComponent("coremldata.bin")
            let marker = directory.appendingPathComponent(ModelNames.Nemotron3.weightsVersionFile)
            let silence = directory.appendingPathComponent(ModelNames.Nemotron3.silenceEmbeddingFile)
            let attributes = try? FileManager.default.attributesOfItem(atPath: silence.path)
            return NemotronDiarizationPolicy.isInstalled(
                cachedVersion: try? String(contentsOf: marker, encoding: .utf8),
                expectedVersion: ModelNames.Nemotron3.weightsVersion,
                hasCompiledManifest: FileManager.default.fileExists(atPath: manifest.path),
                silenceEmbeddingByteCount: (attributes?[.size] as? NSNumber)?.intValue
            )
        }
        #else
        return false
        #endif
    }

    #if canImport(FluidAudio)
    nonisolated static func loadNemotronLocal() async throws -> Nemotron3Models {
        let config = Nemotron3Config.fast32
        var localConfig = config
        localConfig.modelFileName = "\(config.hubSubdirectory)/\(config.modelFileName)"
        return try await Nemotron3Models.load(
            config: localConfig,
            directory: FluidAudioDiarizationModelRuntime.nemotronDirectory,
            computeUnits: .cpuAndNeuralEngine
        )
    }

    static var sortformerConfig: SortformerConfig { .fastV2_1 }

    static var sortformerDirectory: URL {
        ModelStore.modelsDirectory.appendingPathComponent(Repo.sortformer.folderName)
    }

    static var sortformerBundleName: String {
        ModelNames.Sortformer.bundle(for: sortformerConfig) ?? ModelNames.Sortformer.defaultBundle
    }

    static var isSortformerInstalled: Bool {
        isSortformerInstalled()
    }

    static func isSortformerInstalled(
        directory: URL = sortformerDirectory,
        enumerate: (String) -> [String]? = FluidAudioRuntimePolicy.modelContents,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        FluidAudioRuntimePolicy.missingFiles(
            [sortformerBundleName],
            in: directory,
            enumerate: enumerate,
            fileExists: fileExists
        ).isEmpty
    }

    static var pyannoteDirectory: URL {
        ModelStore.modelsDirectory.appendingPathComponent(Repo.diarizer.folderName)
    }

    static var pyannoteCacheManifest: PyannoteDiarizationCache.Manifest {
        PyannoteDiarizationCache.Manifest(
            directory: pyannoteDirectory,
            compiledModels: [
                ModelNames.OfflineDiarizer.segmentationPath, ModelNames.OfflineDiarizer.fbankPath,
                ModelNames.OfflineDiarizer.embeddingPath, ModelNames.OfflineDiarizer.pldaRhoPath
            ],
            parametersFile: ModelNames.OfflineDiarizer.pldaParameters,
            expectedRevision: Repo.diarizer.revision
        )
    }
    #endif
}
