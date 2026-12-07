import LVAppUI
import Testing

@MainActor
struct SettingsDebounceTests {
    @Test func editsCoalesceAndFlushPersistsImmediately() async {
        var saved: [String] = []
        let saves = SettingsDebounce<String>(delay: .seconds(5)) { saved.append($0) }
        saves.submit("T")
        saves.submit("Te")
        saves.submit("Term")
        #expect(saved.isEmpty)
        #expect(saves.hasPendingWork)
        await saves.flush()
        #expect(saved == ["Term"])
        #expect(!saves.hasPendingWork)
    }

    @Test func timerCommitsTheLastValueWithoutAFlush() async throws {
        let (writes, continuation) = AsyncStream<Int>.makeStream()
        let saves = SettingsDebounce<Int>(delay: .milliseconds(20)) { continuation.yield($0) }
        saves.submit(1)
        saves.submit(2)
        var iterator = writes.makeAsyncIterator()
        #expect(await iterator.next() == 2)
        await saves.flush()
        #expect(!saves.hasPendingWork)
    }

    @Test func inFlightWriteCannotOverwriteTheNewerSnapshot() async {
        var saved: [Int] = []
        let (started, firstStarted) = AsyncStream<Void>.makeStream()
        let (unblock, releaseFirst) = AsyncStream<Void>.makeStream()
        let saves = SettingsDebounce<Int>(delay: .milliseconds(10)) { value in
            if value == 1 {
                firstStarted.yield()
                var iterator = unblock.makeAsyncIterator()
                _ = await iterator.next()
            }
            saved.append(value)
        }
        saves.submit(1)
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        saves.submit(2)
        let flushing = Task { await saves.flush() }
        await Task.yield()
        releaseFirst.yield()
        await flushing.value
        #expect(saved == [1, 2])
        #expect(!saves.hasPendingWork)
    }

    @Test func retentionKeepsLegacyValuesAndConfirmsOnlyShortening() {
        #expect(RetentionChoices.days(including: 120).contains(120))
        #expect(RetentionChoices.label(7) == "Kept 7 days")
        #expect(RetentionChoices.label(0) == "Kept forever")
        #expect(RetentionChoices.shortensAudio(from: 0, to: 30, meetingDays: 0))
        #expect(!RetentionChoices.shortensAudio(from: 0, to: 30, meetingDays: 7))
    }
}
