import Foundation
import LVCore
import Testing

@Test func desktopExperimentsRequireOptInAndPersistIndependently() throws {
    let experiments: [DesktopLabs.Feature] = [
        .liveDictation, .spokenStop, .longDictation, .excludeDictation, .speakerphone, .referenceReduction, .localControl, .annotate
    ]
    var settings = AppSettings()
    #expect(experiments.allSatisfy { !settings.desktopLabs[$0] })
    for feature in experiments {
        settings.desktopLabs[feature] = true
        let bytes = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(AppSettings.self, from: bytes)
        #expect(experiments.filter { restored.desktopLabs[$0] } == [feature])
        settings.desktopLabs[feature] = false
    }
}

@Suite("HostTime")
struct HostTimeTests {
    @Test func machRoundTrip() {
        let t = HostTime(nanos: 123_456_789_000)
        let back = HostTime(machTicks: t.machTicks)
        // Integer division may lose < 1 tick (≈ 42 ns on Apple Silicon).
        #expect(back.nanos <= t.nanos)
        #expect(t.nanos - back.nanos < 100)
    }

    @Test func secondsAndAdding() {
        let a = HostTime(nanos: 2_000_000_000)
        let b = a.adding(seconds: 1.5)
        #expect(b.nanos == 3_500_000_000)
        #expect(b.seconds(since: a) == 1.5)
        #expect(a.seconds(since: b) == -1.5)
        #expect(HostTime(nanos: 10).adding(seconds: -1).nanos == 0)
    }

    @Test func nowIsMonotonic() {
        let a = HostTime.now()
        let b = HostTime.now()
        #expect(b >= a)
    }

    @Test func rangesClampInvertedBounds() {
        let r = MuteRange(start: HostTime(nanos: 10), end: HostTime(nanos: 5))
        #expect(r.end == r.start)
        let g = TimelineGap(start: HostTime(nanos: 10), end: HostTime(nanos: 5), reason: .unknown)
        #expect(g.end == g.start)
    }
}

@Suite("Manifest")
struct ManifestTests {
    /// Locates the committed manifest relative to this source file (repo/Tests/LVCoreTests/...).
    static var manifestURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/ModelManifest.json")
    }

    @Test func committedManifestDecodesAndIsComplete() throws {
        let data = try Data(contentsOf: Self.manifestURL)
        let manifest = try JSONDecoder().decode(ModelManifest.self, from: data)
        #expect(manifest.schemaVersion == ModelManifest.supportedSchemaVersion)
        #expect(manifest.platform.architecture == "arm64")

        let asr = try #require(manifest.component(.asr))
        #expect(asr.files.count == 21)
        #expect(asr.contract["blankId"]?.intValue == 1024)
        #expect(asr.contract["durationBins"]?.intArray == [0, 1, 2, 3, 4])
        #expect(asr.files.reduce(Int64(0)) { $0 + $1.bytes } == 464_413_247)

        let dia = try #require(manifest.component(.diarizer))
        #expect(dia.files.count == 11)
        #expect(dia.contract["speakers"]?.intValue == 4)
        #expect(dia.files.reduce(Int64(0)) { $0 + $1.bytes } == 255_250_294)

        for f in asr.files + dia.files {
            #expect(f.sha256.count == 64)
            #expect(f.sha256.allSatisfy { "0123456789abcdef".contains($0) })
            #expect(!f.path.hasPrefix("/"))
            #expect(!f.path.contains(".."))
        }
    }

    @Test func jsonValueDecodesMixedTypes() throws {
        let json = #"{"a": 1, "b": [0, 2], "c": "x", "d": true, "e": null, "f": {"g": 1.5}}"#
        let v = try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
        #expect(v["a"]?.intValue == 1)
        #expect(v["b"]?.intArray == [0, 2])
        #expect(v["c"] == .string("x"))
        #expect(v["d"] == .bool(true))
        #expect(v["e"] == .null)
        #expect(v["f"] == .object(["g": .number(1.5)]))
    }
}

@Suite("Errors and storage types")
struct ContractTypeTests {
    @Test func meetingSettingsRoundTripAndDefaultSafely() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(legacy.meetingSystemAudio == .allApps)
        #expect(legacy.calendarReminderLead == .two)
        #expect(legacy.excludedCalendarIDs.isEmpty)
        #expect(!legacy.hideFreeCalendarEvents && !legacy.hideUnansweredCalendarInvites)

        var settings = legacy
        settings.meetingSystemAudio = .application(bundleID: "test.meeting", name: "Meeting App")
        settings.calendarReminderLead = .thirty
        settings.excludedCalendarIDs = ["personal", "shared"]
        settings.hideFreeCalendarEvents = true
        settings.hideUnansweredCalendarInvites = true
        let encoded = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(AppSettings.self, from: encoded) == settings)

        let malformed = Data(#"{"meetingSystemAudio":{"futureScope":{}},"calendarReminderLead":999}"#.utf8)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: malformed)
        #expect(decoded.meetingSystemAudio == .microphoneOnly)
        #expect(decoded.calendarReminderLead == .two)
    }

    @Test func exitCodes() {
        #expect(ModelError.missingFile(component: "asr", path: "x").exitCode == 3)
        #expect(ModelError.hashMismatch(component: "asr", path: "x").exitCode == 4)
        #expect(ModelError.unexpectedFile(component: "asr", path: "x").exitCode == 5)
        #expect(ModelError.loadFailed(component: "asr", reason: "x").exitCode == 6)
    }

    @Test func editsRoundTripWithStructKeys() throws {
        let a = SpeakerKey(source: .systemAudio, slot: 1)
        let b = SpeakerKey(source: .systemAudio, slot: 2)
        let edits = MeetingEdits(textOverrides: ["s1": "hi"], speakerNames: [a: "Ana"], speakerMerges: [b: a], segmentSpeaker: ["s2": b])
        let data = try JSONEncoder().encode(edits)
        let back = try JSONDecoder().decode(MeetingEdits.self, from: data)
        #expect(back == edits)
    }

    @Test func attributionRoundTrip() throws {
        let values: [Attribution] = [
            .speaker(SpeakerKey(source: .microphone, slot: 1)),
            .overlap([SpeakerKey(source: .systemAudio, slot: 1), SpeakerKey(source: .systemAudio, slot: 3)]),
            .unknown(.systemAudio),
        ]
        let back = try JSONDecoder().decode([Attribution].self, from: JSONEncoder().encode(values))
        #expect(back == values)
    }

    @Test func settingsFromOlderFileKeepValuesAndDefaultNewKeys() throws {
        let json = """
        {"hotkey":{"trigger":"rightCommand","holdThresholdSeconds":0.4,"tapTogglesHandsFree":false,"holdSpaceToMute":true,"escapeCancels":true},
         "appleIntelligenceCleanup":true,"retainDictationAudio":false,"historyRetentionDays":7,"meetingRetentionDays":30,
         "pasteSettleMilliseconds":200,"restoreClipboard":false}
        """
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(settings.hotkey.trigger == .rightCommand)
        #expect(settings.hotkey.holdThresholdSeconds == 0.4)
        #expect(settings.hotkey.confirmLongCancel)
        #expect(settings.hotkey.pasteLastPickerShortcut)
        #expect(settings.appleIntelligenceCleanup && settings.historyRetentionDays == 7 && !settings.restoreClipboard)
        #expect(settings.dictationStyle == .polished)
        #expect(!settings.removeFillerWords && !settings.spokenFormatting && !settings.output.spokenNumbers)
        #expect(settings.hideOverlaysFromScreenSharing && settings.offerToRecordCalls)
        #expect(!settings.onboardingCompleted)
        #expect(settings.copyShortcut == CopyShortcutConfiguration())
        #expect(settings.copyShortcut.isEnabled)
        #expect(settings.copyShortcut.displayString == "⌃⌥D")
    }

    @Test func copyShortcutRoundTripValidationAndLegacyTolerance() throws {
        let def = CopyShortcutConfiguration()
        #expect(def.isEnabled)
        #expect(def.keyCode == 0x02)
        #expect(def.modifiers == [.control, .option])
        #expect(def.displayString == "⌃⌥D")
        #expect(def.spokenDescription == "Control–Option–D")
        #expect(def.isValid)

        // Custom binding and disabled state round-trip cleanly.
        var custom = AppSettings()
        custom.copyShortcut = CopyShortcutConfiguration(isEnabled: false, keyCode: 0x03, modifiers: [.control, .shift])
        let decodedCustom = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(custom))
        #expect(decodedCustom == custom)
        #expect(!decodedCustom.copyShortcut.isEnabled)
        #expect(decodedCustom.copyShortcut.displayString == "⌃⇧F")

        // Corrupt `copyShortcut` payload falls back to default without resetting other settings.
        let corrupt = try JSONDecoder().decode(
            AppSettings.self,
            from: Data(#"{"restoreClipboard":false,"historyRetentionDays":14,"copyShortcut":"broken"}"#.utf8)
        )
        #expect(!corrupt.restoreClipboard)
        #expect(corrupt.historyRetentionDays == 14)
        #expect(corrupt.copyShortcut == CopyShortcutConfiguration())

        // Unknown future modifier tokens are ignored while valid ones survive.
        let futureMods = try JSONDecoder().decode(
            CopyShortcutConfiguration.self,
            from: Data(#"{"isEnabled":true,"keyCode":2,"modifiers":["control","hyper","option"]}"#.utf8)
        )
        #expect(futureMods == def)

        // Validation rules: modifier-only, missing ⌃/⌘, and bare ⌘+<letter> (e.g. ⌘V) are rejected;
        // function keys with ⌘ and multi-modifier ⌘ chords are accepted.
        #expect(CopyShortcutConfiguration(keyCode: 0x3D, modifiers: [.option]).validationIssue == .modifierOnlyKey)
        #expect(CopyShortcutConfiguration(keyCode: 0xFF, modifiers: [.control]).validationIssue == .unsupportedKey)
        #expect(CopyShortcutConfiguration(keyCode: 0x02, modifiers: []).validationIssue == .missingPrimaryModifier)
        #expect(CopyShortcutConfiguration(keyCode: 0x02, modifiers: [.option]).validationIssue == .missingPrimaryModifier)
        #expect(CopyShortcutConfiguration(keyCode: 0x02, modifiers: [.option, .shift]).validationIssue == .missingPrimaryModifier)
        #expect(CopyShortcutConfiguration(keyCode: 0x09 /* V */, modifiers: [.command]).validationIssue == .reservedCommandShortcut)
        #expect(CopyShortcutConfiguration(keyCode: 0x02, modifiers: [.command, .shift]).isValid)
        #expect(CopyShortcutConfiguration(keyCode: 0x60 /* F5 */, modifiers: [.command]).isValid)
    }

    @Test func onboardingCompletedRoundTripsAndToleratesBadValues() throws {
        #expect(!AppSettings().onboardingCompleted)
        var settings = AppSettings()
        settings.onboardingCompleted = true
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(back.onboardingCompleted)
        #expect(back == settings)
        let wrongType = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"onboardingCompleted":"yes","restoreClipboard":false}"#.utf8))
        #expect(!wrongType.onboardingCompleted)
        #expect(!wrongType.restoreClipboard)
    }

    /// Saved settings from before enhanced mode existed (or with a corrupt value) must never
    /// turn on the Accessibility-dependent mode.
    @Test func enhancedModeIsOffByDefaultAndNeverImplied() throws {
        #expect(!AppSettings().accessibilityEnhancedMode)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"onboardingCompleted":true,"restoreClipboard":true,"hotkey":{"trigger":"rightOption"}}"#.utf8))
        #expect(!legacy.accessibilityEnhancedMode)
        let wrongType = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"accessibilityEnhancedMode":"yes"}"#.utf8))
        #expect(!wrongType.accessibilityEnhancedMode)
        var on = AppSettings()
        on.accessibilityEnhancedMode = true
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(on))
        #expect(back.accessibilityEnhancedMode)
    }

    @Test func settingsRoundTripAndUnknownStyleFallsBack() throws {
        var settings = AppSettings()
        settings.dictationStyle = .notes
        settings.hideOverlaysFromScreenSharing = false
        settings.hotkey.confirmLongCancel = false
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(back == settings)
        let future = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"dictationStyle":"shouty"}"#.utf8))
        #expect(future.dictationStyle == .polished)
    }

    @Test func historyEntryWithoutTargetDecodes() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","createdAt":0,"rawText":"a","finalText":"A","cleanupApplied":false,"outcome":"pasted","durationSeconds":1}"#
        let entry = try JSONDecoder().decode(DictationEntry.self, from: Data(json.utf8))
        #expect(entry.targetBundleID == nil)
        let withTarget = DictationEntry(rawText: "a", finalText: "A", cleanupApplied: false, outcome: "pasted", durationSeconds: 1, targetBundleID: "com.example.notes")
        #expect(try JSONDecoder().decode(DictationEntry.self, from: JSONEncoder().encode(withTarget)) == withTarget)
    }

    @Test func editsWithoutDeletedSegmentsDecode() throws {
        let json = #"{"textOverrides":{"s1":"hi"},"speakerNames":[],"speakerMerges":[],"segmentSpeaker":{}}"#
        let edits = try JSONDecoder().decode(MeetingEdits.self, from: Data(json.utf8))
        #expect(edits.textOverrides == ["s1": "hi"])
        #expect(edits.deletedSegments.isEmpty)
        let deleted = MeetingEdits(deletedSegments: ["s2"])
        #expect(try JSONDecoder().decode(MeetingEdits.self, from: JSONEncoder().encode(deleted)) == deleted)
    }

    @Test func meetingParitySettingsDefaultsAndTolerantDecoding() throws {
        let defaults = AppSettings()
        #expect(defaults.liveRollingTranscription)
        #expect(!defaults.autoExportMarkdown)
        #expect(defaults.autoExportFolderPath == nil)
        #expect(defaults.meetingAudioRetentionDays == 0)
        #expect(defaults.showCalendarReminders)

        var custom = AppSettings()
        custom.liveRollingTranscription = false
        custom.autoExportMarkdown = true
        custom.autoExportFolderPath = "/tmp/BellaVox Meetings"
        custom.meetingAudioRetentionDays = 14
        custom.showCalendarReminders = false
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(custom))
        #expect(decoded == custom)

        // Corrupt values fall back safely without disturbing other settings.
        let corrupt = try JSONDecoder().decode(
            AppSettings.self,
            from: Data(#"{"liveRollingTranscription":"yes","autoExportMarkdown":123,"meetingAudioRetentionDays":-5,"showCalendarReminders":null}"#.utf8)
        )
        #expect(corrupt.liveRollingTranscription)
        #expect(!corrupt.autoExportMarkdown)
        #expect(corrupt.meetingAudioRetentionDays == 0)
        #expect(corrupt.showCalendarReminders)
    }

    @Test func settingsFromTheRemovedMeetConnectorBuildStillDecode() throws {
        // A settings file written by the short-lived Meet call-exit build carries
        // `stopRecordingOnCallExit`. It must decode without resetting anything else.
        let json = #"{"offerToRecordCalls":false,"liveRollingTranscription":false,"meetingRetentionDays":45,"stopRecordingOnCallExit":true}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(!decoded.offerToRecordCalls)
        #expect(!decoded.liveRollingTranscription)
        #expect(decoded.meetingRetentionDays == 45)
        let reencoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
        #expect(reencoded?["stopRecordingOnCallExit"] == nil)
    }

    @Test func rollingTranscriptAndDocumentStateRoundTrip() throws {
        let segment = TranscriptSegment(
            id: "microphone-1000",
            source: .microphone,
            attribution: .unknown(.microphone),
            start: 1.0,
            end: 3.5,
            text: "Hello world.",
            words: [TimedWord(text: "Hello", start: 1.0, end: 1.5, confidence: 0.9), TimedWord(text: "world.", start: 1.6, end: 3.5, confidence: 0.95)]
        )
        let rolling = RollingTranscript(
            revision: 3,
            coveredSecondsBySource: [.microphone: 12.0, .systemAudio: 10.5],
            coveredSeconds: 10.5,
            segments: [segment],
            lastRewriteRevision: 2,
            lastRewriteFromSeconds: 4.0,
            isIncomplete: false,
            errorMessage: nil
        )
        let back = try JSONDecoder().decode(RollingTranscript.self, from: JSONEncoder().encode(rolling))
        #expect(back == rolling)

        let header = MeetingHeader(title: "Sync", origin: HostTime(nanos: 1), sources: [.microphone])
        let activeDoc = MeetingDocument(header: header, derived: nil, edits: MeetingEdits(), trackURLs: [:], rolling: rolling, isRecordingActive: true)
        #expect(activeDoc.transcriptState == .inProgress)

        let interruptedDoc = MeetingDocument(header: header, derived: nil, edits: MeetingEdits(), trackURLs: [:], rolling: rolling, isRecordingActive: false)
        #expect(interruptedDoc.transcriptState == .interrupted)

        var endedHeader = header
        endedHeader.endedAt = Date()
        let emptyEnded = MeetingDocument(header: endedHeader, derived: nil, edits: MeetingEdits(), trackURLs: [:])
        #expect(emptyEnded.transcriptState == .none)
    }
}

@Test func vocabularySettingsDefaultOnAndDecodeOlderSettings() throws {
    let older = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"restoreClipboard":false}"#.utf8))
    #expect(older.screenVocabulary)
    #expect(older.learnFromCorrections)
    #expect(!older.restoreClipboard)
    let disabled = AppSettings(screenVocabulary: false, learnFromCorrections: false)
    #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(disabled)) == disabled)
}
