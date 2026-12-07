import Foundation
import Testing
@testable import LMS_StreamTest

/// The Audio Format presets against LMS's TranscodingHelper: the list is an
/// ordered wish list, and "Prefer native format" (LMS default) moves a file's
/// own type to the front when the player advertises it. So a preset may only
/// list a format it is happy to receive as it is (bd qtqa: Opus/Ogg streamed
/// FLAC; bd y9kp: WAV did too, and the screen's text had drifted from the lists).
struct AudioFormatPresetTests {
    static let presets = SettingsManager.AudioFormat.allCases.filter { $0 != .custom }

    @Test func theScreenListsExactlyTheCodesThePresetAdvertises() {
        for preset in Self.presets {
            let shown = preset.description.split(separator: ":").last!
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let advertised = preset.capabilities.split(separator: ",").map(String.init)
            #expect(shown == advertised, "\(preset.displayName)")
        }
    }

    @Test func onlyTheFLACPresetAdvertisesFLAC() {
        for preset in Self.presets {
            let codes = preset.capabilities.split(separator: ",").map(String.init)
            #expect(codes.contains("flc") == (preset == .flac), "\(preset.displayName)")
        }
    }

    /// An AAC file in m4a is type "mp4" to LMS: nothing promotes it, so the
    /// first of aac/mp3 in the list decides between passthrough and a lossy
    /// re-encode (stock mp4→mp3 rule).
    @Test func lossyPresetsPassAACThroughBeforeFallingBackToMP3() {
        for preset in [SettingsManager.AudioFormat.opus, .oggVorbis, .aacPreferred] {
            let codes = preset.capabilities.split(separator: ",").map(String.init)
            #expect(codes.firstIndex(of: "aac")! < codes.firstIndex(of: "mp3")!, "\(preset.displayName)")
        }
    }

    /// LMS streams a DSD file as it is only to a player that lists its type.
    /// Only the lossless presets ask for it: a DSD track is about 40 MB a minute.
    @Test func onlyTheLosslessPresetsAdvertiseDSD() {
        for preset in Self.presets {
            let codes = preset.capabilities.split(separator: ",").map(String.init)
            #if os(iOS)
            let expected = preset == .flac || preset == .wavSeekable
            #else
            let expected = false
            #endif
            #expect(codes.contains("dsf") == expected, "\(preset.displayName)")
            #expect(codes.contains("dff") == expected, "\(preset.displayName)")
        }
    }

    /// ALAC streamed as it is ends early after a seek, so no preset asks for it;
    /// LMS then converts it. DSD is last so no PCM → DSD server rule comes first.
    @Test func noPresetAdvertisesALACAndDSDComesLast() {
        for preset in Self.presets {
            let codes = preset.capabilities.split(separator: ",").map(String.init)
            #expect(!codes.contains("alc"), "\(preset.displayName)")
            if let dsf = codes.firstIndex(of: "dsf") {
                #expect(Array(codes[dsf...]) == ["dsf", "dff"], "\(preset.displayName)")
            }
        }
    }

    @Test func dsdGainIsOneOfTheTwoOfferedValues() {
        #expect(SettingsManager.dsdGain(stored: nil) == 0)
        #expect(SettingsManager.dsdGain(stored: 6) == 6)
        #expect(SettingsManager.dsdGain(stored: 3) == 0)
    }

    @Test func dsdIsConvertedAtARateTheMaxSampleRateAllows() {
        #expect(SettingsManager.dsdConversionRate(maxSampleRate: 192000) == 88200)
        #expect(SettingsManager.dsdConversionRate(maxSampleRate: 96000) == 88200)
        #expect(SettingsManager.dsdConversionRate(maxSampleRate: 48000) == 44100)
        #expect(SettingsManager.dsdConversionRate(maxSampleRate: 44100) == 44100)
    }
}
