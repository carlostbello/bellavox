import Foundation
import LVCore
import Testing

@Suite struct DictationSoundsTests {
    @Test func pickerOrderAndCueFallbacks() {
        #expect(DictationSoundSet.allCases == [.classic, .signature, .click, .soft, .riseAndFall, .wood, .analog, .thock])
        #expect(DictationSoundSet.available == [.classic, .signature, .click, .soft, .wood, .analog, .thock])
        #expect(DictationSoundSet.riseAndFall.playing == .classic)
        #expect(DictationSoundSet.wood.playing == .wood)
        for set in DictationSoundSet.allCases {
            let classicLike = set == .classic || set == .riseAndFall
            let noDone = classicLike || set == .thock
            #expect(set.playback(for: .done) == (noDone ? .silent : .wav(set: set, cue: .done)))
            #expect(set.playback(for: .error) == (classicLike ? .basso : .wav(set: set, cue: .error)))
            #expect(set.playback(for: .success) == .wav(set: set, cue: classicLike ? .stop : .success))
        }
        #expect(DictationSoundSet.riseAndFall.playback(for: .start) == .wav(set: .soft, cue: .start))
        #expect(DictationSoundSet.riseAndFall.playback(for: .cancel) == .wav(set: .classic, cue: .cancel))
    }

    @Test func audioSettingsDecodeOlderProfilesAndRoundTripNewChoices() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(legacy.soundEffects)
        #expect(legacy.soundTheme == .classic)
        #expect(legacy.microphoneUID == nil)
        #expect(legacy.avoidBluetoothMicrophone)
        #expect(!legacy.releaseMicrophoneWhileIdle)
        let unknownTheme = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"soundTheme":"future"}"#.utf8))
        #expect(unknownTheme.soundTheme == .classic)
        let changed = AppSettings(soundEffects: false, soundTheme: .thock, microphoneUID: "device-uid",
                                  microphoneName: "Desk Mic", avoidBluetoothMicrophone: false, releaseMicrophoneWhileIdle: true)
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(changed)) == changed)
    }

    @Test func hexOutputDisableValues() {
        for value in [nil, "", "0", "False"] { #expect(!DictationSoundSet.outputDisabled(value)) }
        for value in ["1", "yes", "true"] { #expect(DictationSoundSet.outputDisabled(value)) }
    }
}
