//
//  TranscriptionLanguageSupport.swift
//  Kurn
//
//  Whether a `MeetingLanguage` is expected to work with a given
//  `TranscriptionEngine`, so language pickers can warn up front instead of
//  the user only finding out via a transcription-time error.
//

import Foundation
import KurnCore
import Speech

enum TranscriptionLanguageSupport {

    /// A UI preference, not a transcription hint: Auto still reaches the
    /// pipeline unchanged, even when the device prefers Mandarin.
    static func primaryGroupingLanguage(
        for language: MeetingLanguage,
        preferredLanguage: String? = Locale.preferredLanguages.first
    ) -> MeetingLanguage {
        guard language == .autoDetect, let preferredLanguage else { return language }
        return MeetingLanguage(detectedCode: preferredLanguage)
    }

    /// Mandarin cannot use any current FluidAudio batch model; keep a stored
    /// selection represented in the Picker even when it is not a primary choice.
    static func primaryEngines(
        for language: MeetingLanguage,
        selectedEngine: TranscriptionEngine,
        preferredLanguage: String? = Locale.preferredLanguages.first
    ) -> [TranscriptionEngine] {
        let groupingLanguage = primaryGroupingLanguage(for: language, preferredLanguage: preferredLanguage)
        guard groupingLanguage == .chinese else { return TranscriptionEngine.allCases }
        return TranscriptionEngine.allCases.filter { engine in
            engine == selectedEngine || engine != .fluidAudioParakeet
                || FluidAudioASRModel.allCases.contains { $0.supports(groupingLanguage) }
        }
    }

    static func isSupported(
        _ language: MeetingLanguage,
        by engine: TranscriptionEngine,
        fluidAudioASRModel: FluidAudioASRModel
    ) -> Bool {
        engine == .fluidAudioParakeet
            ? fluidAudioASRModel.supports(language)
            : isSupported(language, by: engine)
    }

    /// `.autoDetect` is always considered supported (every engine has some
    /// notion of auto-detection or ignores the hint entirely).
    static func isSupported(_ language: MeetingLanguage, by engine: TranscriptionEngine) -> Bool {
        guard let code = language.whisperCode else { return true }
        switch engine {
        case .whisperAPI, .whisperCpp:
            // Whisper's cloud API is the source of our language table, and
            // whisper.cpp runs the same models, so both cover all of it.
            // `.whisperAPI` now covers every configurable cloud vendor
            // (OpenAI, Groq, ElevenLabs, or a custom endpoint) — ElevenLabs
            // also documents broad multilingual coverage (99 languages,
            // including Portuguese), so treating it the same is accurate.
            return true
        case .fluidAudioParakeet:
            return fluidAudioCodes.contains(code)
        case .appleSpeech:
            return appleSpeechCodes.contains(code)
        }
    }

    /// Languages supported by FluidAudio's on-device multilingual Parakeet
    /// TDT v3 model ("25 European languages" per FluidAudio's docs; codes
    /// sourced from the underlying nvidia/parakeet-tdt-0.6b-v3 model card).
    /// Revisit if FluidAudio changes the bundled batch ASR model.
    private static let fluidAudioCodes: Set<String> = [
        "en", "es", "fr", "de", "it", "pt", "nl", "pl", "cs", "sk", "hu", "ro",
        "bg", "hr", "sl", "da", "sv", "fi", "et", "lv", "lt", "el", "mt", "ru", "uk"
    ]

    /// Locales Apple's on-device speech recognizer actually ships, queried
    /// live rather than hardcoded since it varies by iOS version/device.
    private static let appleSpeechCodes: Set<String> = {
        Set(SFSpeechRecognizer.supportedLocales().map { String($0.identifier.prefix(2)) })
    }()
}
