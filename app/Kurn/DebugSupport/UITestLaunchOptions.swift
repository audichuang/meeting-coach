//
//  UITestLaunchOptions.swift
//  Kurn
//
//  Launch arguments only the UI test flows pass. `#if DEBUG` only, compiled
//  out of Release, like the "UI-Testing-Screenshots" seam in `KurnApp`.
//

#if DEBUG
import KurnCore
import UIKit

enum UITestLaunchOptions {
    /// Turns off UIKit animations — sheet presentation, navigation pushes,
    /// swipe-action reveals. A tap that lands while one of them is still
    /// running is silently dropped, which is the commonest source of a flow
    /// failing later on an unrelated "element missing"; without them each
    /// transition also stops costing its animation time.
    static let disableAnimations = "UI-Testing-DisableAnimations"

    @MainActor
    static func apply(arguments: [String] = ProcessInfo.processInfo.arguments) {
        if arguments.contains(disableAnimations) {
            UIView.setAnimationsEnabled(false)
        }
        if arguments.contains("UI-Testing-Screenshots") {
            applyTranscriptionFixture()
        }
    }

    static var transcriptionAdvancedExpanded: Bool {
        ProcessInfo.processInfo.environment["KURN_DEBUG_TRANSCRIPTION_ADVANCED"] == "1"
    }

    @MainActor
    static func makeModelDownloadController() -> ModelDownloadController {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("UI-Testing-Screenshots"),
              process.environment["KURN_DEBUG_TRANSCRIPTION_MODELS_MISSING"] == "1" else {
            return ModelDownloadController(runtimeFailureCenter: .default)
        }
        return ModelDownloadController(
            runtimeFailureCenter: .default,
            isFluidAudioASRInstalled: { _ in false },
            isFluidAudioUnifiedStreamingInstalled: { false },
            isAutomaticFluidAudioLiveInstalled: { false }
        )
    }

    /// Override launch-only preferences without changing the user's stored
    /// engine/model or needing a download to reach the incompatible states.
    private static func applyTranscriptionFixture() {
        let environment = ProcessInfo.processInfo.environment
        let values = [
            "settings.defaultLanguage": environment["KURN_DEBUG_TRANSCRIPTION_LANGUAGE"].map {
                MeetingLanguage(detectedCode: $0).rawValue
            },
            "settings.transcriptionEngine": environment["KURN_DEBUG_TRANSCRIPTION_ENGINE"],
            "settings.fluidAudioASRModel": environment["KURN_DEBUG_TRANSCRIPTION_ASR_MODEL"],
            "settings.fluidAudioLiveModel": environment["KURN_DEBUG_TRANSCRIPTION_LIVE_MODEL"],
            "settings.liveTranscriptionEnabled": environment["KURN_DEBUG_TRANSCRIPTION_LIVE_ENABLED"]
        ].compactMapValues { $0 }
        guard !values.isEmpty else { return }
        let defaults = UserDefaults.standard
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        for (key, value) in values {
            arguments[key] = value
        }
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}
#endif
