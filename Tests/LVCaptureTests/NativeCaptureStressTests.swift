import AVFAudio
import CoreAudio
import Foundation
import LVCore
import LVTestSupport
import Synchronization
import Testing
@testable import LVCapture

@Suite struct NativeCaptureStressTests {
    @Test func overflowBelongsToFirstBlockAfterLoss() throws {
        let ring = StampedSampleRing(sampleCapacity: 4, blockCapacity: 2)
        func write() {
            let sample: Float = 1
            withUnsafePointer(to: sample) { ring.samples.stage($0, count: 1) }
            ring.commit(sampleCount: 1, stamp: BlockStamp(hostTicks: 1, sampleRate: 16_000, frameCount: 1, channelCount: 1))
        }
        write()
        write()
        ring.dropBlock(sampleCount: 1)
        #expect(ring.popBlock()?.stamp.droppedBefore == 0)
        write()
        #expect(ring.popBlock()?.stamp.droppedBefore == 0)
        #expect(ring.popBlock()?.stamp.droppedBefore == 1)
    }

    @Test func configurationBurstSchedulesOneRecovery() async throws {
        let gate = RouteChangeGate()
        let calls = Mutex(0)
        for _ in 0..<1024 {
            gate.request { calls.withLock { $0 += 1 } }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(calls.withLock { $0 } == 1)
        withExtendedLifetime(gate) {}
    }

    @Test func missingMicrophoneRetriesOnlyForCurrentSession() async {
        for stopAfter in 1...4 {
            var calls = 0
            let result = await SystemRestartBackoff.microphone.run(
                shouldContinue: { calls < stopAfter }, sleep: { _ in },
                attempt: { () throws -> Int in
                    calls += 1
                    if calls < 4 { throw CaptureError.noInputDevice }
                    return calls
                }
            )
            #expect(calls == stopAfter)
            switch result {
            case .abandoned: #expect(stopAfter < 4)
            case .succeeded: #expect(stopAfter == 4)
            case .failed: Issue.record("Transient failure became terminal")
            }
        }
    }

    @Test func overlappingRingsReanchorEvenWithinJitterTolerance() throws {
        let assembler = CanonicalStreamAssembler()
        let now = HostTime(nanos: 1_000_000_000)
        let samples = [Float](repeating: 1, count: 160)
        for _ in 0..<64 {
            let ring = StampedSampleRing(sampleCapacity: 256)
            try samples.withUnsafeBufferPointer { ring.samples.stage(try #require($0.baseAddress), count: 160) }
            ring.commit(sampleCount: 160, stamp: BlockStamp(hostTicks: now.machTicks, sampleRate: 16_000, frameCount: 160, channelCount: 1))
            let events = try assembler.drain(ring, now: now)
            guard case .samples(_, let start, true) = events.last else {
                Issue.record("Expected a new segment")
                return
            }
            #expect(start == HostTime(machTicks: now.machTicks))
        }
    }

    @Test(.timeLimit(.minutes(1))) func overlappingEmptySessionsTerminateEvenOnOwnerRelease() async throws {
        let engine = MeetingCaptureEngine(clock: ManualClock())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<256 {
                group.addTask {
                    let stream = try await engine.start(sources: [])
                    await engine.setMicMuted(index.isMultiple(of: 2))
                    await engine.setSystemAudioScope(.device(uid: String(index)))
                    await engine.stop()
                    for await _ in stream { Issue.record("Empty session emitted an event") }
                }
            }
            try await group.waitForAll()
        }
        let stream = try await MeetingCaptureEngine(clock: ManualClock()).start(sources: [])
        for await _ in stream { Issue.record("Released session emitted an event") }
    }

    @Test func deviceAndProcessListsRejectMalformedSizesAndAllowShrinkage() {
        for size: UInt32 in [1, 3, 5, 9, 1_048_580, .max] {
            let result = AudioObjectList.read(byteCount: size) { _, _ in
                Issue.record("Invalid capacity reached HAL")
                return noErr
            }
            #expect(result == nil)
        }
        for size: UInt32 in [0, 4, 5, 8, 12, .max] {
            let result = AudioObjectList.read(byteCount: 8) { capacity, buffer in
                #expect(capacity == 8)
                buffer.storeBytes(of: AudioObjectID(42), as: AudioObjectID.self)
                capacity = size
                return noErr
            }
            switch size {
            case 0: #expect(result == [])
            case 4: #expect(result == [42])
            case 8: #expect(result == [42, 0])
            default: #expect(result == nil)
            }
        }
    }

    @Test func invalidBlocksDoNotAdvanceTheCaptureClock() throws {
        let assembler = CanonicalStreamAssembler()
        let now = HostTime(nanos: 1_000_000_000)
        for rate in [Double.nan, .infinity, 0, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            #expect(throws: CaptureError.converterFailed) { try CanonicalResampler(inputSampleRate: rate) }
            let invalid = BlockStamp(hostTicks: 0, sampleRate: rate, frameCount: 1, channelCount: 1)
            #expect(try assembler.ingest(invalid, samples: [1], fallbackNow: now).isEmpty)
        }
        let stamp = BlockStamp(hostTicks: 0, sampleRate: 16_000, frameCount: 2, channelCount: 1)
        #expect(try assembler.ingest(stamp, samples: [1], fallbackNow: now).isEmpty)
        #expect(assembler.ingestedEnd == nil)
        #expect(try assembler.ingest(stamp, samples: [1, 2], fallbackNow: now).count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func repeatedStopFlushesOnlyOnce() async throws {
        let (stream, sink) = MeetingEventSink.make()
        let pipeline = MeetingSourcePipeline(source: .systemAudio, sink: sink, clock: ManualClock())
        let ring = StampedSampleRing(sampleCapacity: 1024)
        let samples = [Float](repeating: 0.5, count: 960)
        try samples.withUnsafeBufferPointer { ring.samples.stage(try #require($0.baseAddress), count: 960) }
        ring.commit(sampleCount: 960, stamp: BlockStamp(hostTicks: 1, sampleRate: 48_000, frameCount: 960, channelCount: 1))
        await pipeline.attach(ring)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<64 { group.addTask { await pipeline.stop() } }
        }
        sink.finish()
        var count = 0
        for await event in stream {
            if case .audio(let chunk) = event.event { count += chunk.samples.count }
            if case .failed = event.event { Issue.record("Converter failed on teardown") }
        }
        #expect(count == 320)
    }

    @Test func malformedFormatsCannotTrapOrGrowWithoutBound() {
        for rate in [Double.nan, .infinity, -.infinity, 0, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            #expect(!StampedSampleRing.supports(rate: rate, channels: 2))
            let ring = StampedSampleRing.sized(sampleRate: rate, channels: .max, seconds: 4)
            #expect(ring.samples.capacity == 16_384)
        }
        #expect(!StampedSampleRing.supports(rate: 48_000, channels: 65_536))
        #expect(StampedSampleRing.sized(sampleRate: 48_000, channels: 2, seconds: 4).samples.capacity == 524_288)
        #expect(StampedSampleRing.sized(sampleRate: 192_000, channels: 128, seconds: 4).samples.capacity == 8_388_608)
    }

    @Test func microphoneWrapsAcrossRouteLayoutsAndRejectsEmptyBuffers() throws {
        let ring = StampedSampleRing(sampleCapacity: 19, blockCapacity: 3)
        let tap = MicrophoneTapFactory.makeTapBlock(ring: ring)
        for index in 0..<512 {
            let interleaved = index.isMultiple(of: 2)
            let rate = [16_000.0, 44_100, 48_000][index % 3]
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: interleaved))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 7))
            let time = AVAudioTime(hostTime: UInt64(index + 1))
            tap(buffer, time)
            #expect(ring.stamps.readableCount == 0)
            buffer.frameLength = 7
            let data = try #require(buffer.floatChannelData)
            for sample in 0..<14 {
                data[interleaved ? 0 : sample / 7][interleaved ? sample : sample % 7] = Float(index + sample)
            }
            if !interleaved {
                let planes = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                let saved = planes[1]
                planes[1].mDataByteSize = 4
                MicrophoneTapFactory.copy(planes.unsafePointer, frames: 7, format: format, when: time, ring: ring)
                planes[1] = saved
                #expect(ring.stamps.readableCount == 0)
            }
            tap(buffer, time)
            tap(buffer, time)
            let block = try #require(ring.popBlock())
            #expect(block.samples == (0..<14).map { Float(index + $0) })
            #expect(block.stamp.isInterleaved == interleaved)
            #expect(block.stamp.sampleRate == rate)
            #expect(block.stamp.hostTicks == UInt64(index + 1))
            #if compiler(>=6.4) && canImport(AVFAudio, _version: 794)
            if #available(macOS 27, *) {
                let immutable = try AVReadOnlyAudioPCMBuffer(format: format, frameCapacity: 7) { list in
                    let planes = UnsafeMutableAudioBufferListPointer(list)
                    for plane in planes.indices {
                        let count = interleaved ? 14 : 7
                        let destination = try #require(planes[plane].mData)
                        destination.copyMemory(from: data[plane], byteCount: count * MemoryLayout<Float>.size)
                        planes[plane].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
                    }
                }
                MicrophoneTapFactory.copy(immutable, when: time, ring: ring)
                let readOnly = try #require(ring.popBlock())
                var expected = block.stamp
                #expect(expected.droppedBefore == index)
                expected.droppedBefore += 1
                #expect(readOnly.samples == block.samples && readOnly.stamp == expected)
            }
            #endif
        }
        #expect(ring.droppedBlockCount == 512)
    }

    @Test func systemIORejectsPartialPlanesAndRecoversWithoutPublishingStaleBytes() throws {
        let ring = StampedSampleRing(sampleCapacity: 13, blockCapacity: 2)
        let callback = SystemTapIOBlockFactory.makeIOBlock(ring: ring, sampleRate: 48_000, tapChannels: 2, tapNonInterleaved: true)
        let list = AudioBufferList.allocate(maximumBuffers: 3)
        defer { free(list.unsafeMutablePointer) }
        var output = AudioBufferList()
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .hostTimeValid
        var samples = (0..<15).map(Float.init)
        try samples.withUnsafeMutableBufferPointer { data in
            let base = try #require(data.baseAddress)
            for index in 0..<3 {
                list[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 20, mData: base + index * 5)
            }
            let valid = list[2]
            for iteration in 1...1_024 {
                timestamp.mHostTime = UInt64(iteration)
                try withUnsafePointer(to: timestamp) { time in
                    switch iteration % 5 {
                    case 0: list[2].mData = nil
                    case 1: list[2].mDataByteSize = 16
                    case 2: list[2].mDataByteSize = 21
                    case 3: list[2].mData = UnsafeMutableRawPointer(base) + 1
                    default: list[2].mNumberChannels = 2
                    }
                    callback(time, list.unsafePointer, time, &output, time)
                    #expect(ring.samples.readableCount == 0 && ring.stamps.readableCount == 0)
                    list[2] = valid
                    base[5] = Float(iteration)
                    callback(time, list.unsafePointer, time, &output, time)
                    let block = try #require(ring.popBlock())
                    #expect(block.samples == [Float(iteration), 6, 7, 8, 9, 10, 11, 12, 13, 14])
                    #expect(block.stamp.hostTicks == UInt64(iteration))
                }
            }
        }
    }
}
