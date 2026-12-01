//
//  TranscriptionLanguageSupportTests.swift
//  KurnTests
//

import KurnCore
import Testing
@testable import Kurn

struct TranscriptionLanguageSupportTests {

    @Test func whisperAPISupportsEveryLanguage() {
        for language in MeetingLanguage.allCases {
            #expect(TranscriptionLanguageSupport.isSupported(language, by: .whisperAPI))
        }
    }

    @Test func whisperCppSupportsEveryLanguage() {
        for language in MeetingLanguage.allCases {
            #expect(TranscriptionLanguageSupport.isSupported(language, by: .whisperCpp))
        }
    }

    @Test func autoDetectIsSupportedByEveryEngine() {
        for engine in TranscriptionEngine.allCases {
            #expect(TranscriptionLanguageSupport.isSupported(.autoDetect, by: engine))
        }
    }

    @Test func fluidAudioSupportsExactlyItsDocumentedTwentyFiveLanguages() {
        let supported = MeetingLanguage.allCases.filter {
            TranscriptionLanguageSupport.isSupported($0, by: .fluidAudioParakeet)
        }
        // 25 languages + autoDetect.
        #expect(supported.count == 26)
        #expect(supported.contains(.english))
        #expect(supported.contains(.portuguese))
        #expect(!supported.contains(.japanese))
        #expect(!supported.contains(.swahili))
    }

    @Test func appleSpeechCheckDoesNotCrash() {
        for language in MeetingLanguage.allCases {
            _ = TranscriptionLanguageSupport.isSupported(language, by: .appleSpeech)
        }
    }

    @Test(arguments: ["zh", "zh-Hans", "zh-Hant"])
    func chinesePrimaryEngineChoices(code: String) {
        let language = MeetingLanguage(detectedCode: code)
        #expect(language == .chinese)
        #expect(FluidAudioASRModel.allCases.allSatisfy { !$0.supports(language) })
        #expect(TranscriptionLanguageSupport.primaryEngines(for: language, selectedEngine: .appleSpeech)
            == [.appleSpeech, .whisperAPI, .whisperCpp])
    }

    @Test(arguments: [MeetingLanguage.english, .autoDetect, .japanese])
    func otherLanguagesKeepExistingEngineChoices(language: MeetingLanguage) {
        #expect(TranscriptionLanguageSupport.primaryEngines(for: language, selectedEngine: .appleSpeech, preferredLanguage: "en-US")
            == TranscriptionEngine.allCases)
    }

    @Test(arguments: FluidAudioASRModel.allCases)
    func storedUnsupportedEngineRemainsVisible(model: FluidAudioASRModel) {
        #expect(!TranscriptionLanguageSupport.isSupported(.chinese, by: .fluidAudioParakeet, fluidAudioASRModel: model))
        #expect(TranscriptionLanguageSupport.primaryEngines(for: .chinese, selectedEngine: .fluidAudioParakeet)
            == TranscriptionEngine.allCases)
    }

    @Test(arguments: ["zh", "zh-Hant-TW", "zh-Hans-CN", "zh-TW"])
    func autoDetectUsesPreferredChineseLocaleForPrimaryGrouping(locale: String) {
        #expect(TranscriptionLanguageSupport.primaryEngines(
            for: .autoDetect, selectedEngine: .appleSpeech, preferredLanguage: locale
        ) == [.appleSpeech, .whisperAPI, .whisperCpp])
    }

    @Test func explicitLanguageOverridesPreferredLocale() {
        #expect(TranscriptionLanguageSupport.primaryEngines(
            for: .english, selectedEngine: .appleSpeech, preferredLanguage: "zh-Hant"
        ) == TranscriptionEngine.allCases)
        #expect(TranscriptionLanguageSupport.primaryEngines(
            for: .chinese, selectedEngine: .appleSpeech, preferredLanguage: "en-US"
        ) == [.appleSpeech, .whisperAPI, .whisperCpp])
    }

    @Test func autoDetectRetainsStoredEngineAndHandlesAbsentLocale() {
        #expect(TranscriptionLanguageSupport.primaryEngines(
            for: .autoDetect, selectedEngine: .fluidAudioParakeet, preferredLanguage: "zh-Hant"
        ) == TranscriptionEngine.allCases)
        #expect(TranscriptionLanguageSupport.primaryEngines(
            for: .autoDetect, selectedEngine: .appleSpeech, preferredLanguage: nil
        ) == TranscriptionEngine.allCases)
    }
}
