import KurnCore

extension ModelDownloadController {
    /// Engine selection is deferred until download success, so the previous
    /// failed choice can differ from the engine currently stored in Settings.
    func clearDiarizationIssues(keeping selected: ModelSet?) {
        for set in [ModelSet.diarization, .fluidAudioDiarization(.nemotron3), .sherpaOnnxDiarization] where set != selected {
            issues[set] = nil
        }
    }

    func clearASRIssues(keeping selected: ModelSet?) {
        issues = issues.filter { set, issue in
            switch set {
            case .onDeviceASR where issue.fromLanguageDetector: return true
            case .whisperCppASR, .fluidAudioASR, .onDeviceASR: return set == selected
            default: return true
            }
        }
    }

    func clearLiveASRIssues(keeping selected: ModelSet?) {
        for set in [ModelSet.liveTranscriptionASR, .fluidAudioUnifiedStreaming] where set != selected {
            issues[set] = nil
        }
    }
}

extension ModelStore.InstalledModel {
    func contains(_ set: ModelSet) -> Bool {
        guard group == set.group else { return false }
        switch set {
        case .whisperCppASR(let model): return folderNames.contains(model.folderName)
        case .fluidAudioASR(let model): return folderNames.contains(model.folderName)
        case .fluidAudioUnifiedStreaming: return folderNames.contains(FluidAudioASRModel.nemotronUnified.folderName)
        default: return true
        }
    }
}
