import Foundation
import LVCore
import Testing
@testable import LVCapture

@Suite struct SPSCRingTests {
    @Test func writeThenReadPreservesOrder() {
        let ring = SPSCRing(capacity: 8, zero: 0)
        let input: [Float] = [1, 2, 3, 4, 5]
        #expect(input.withUnsafeBufferPointer { ring.write($0) })
        #expect(ring.readableCount == 5)
        #expect(ring.read(count: 3) == [1, 2, 3])
        #expect(ring.read(count: 10) == [4, 5])
        #expect(ring.readableCount == 0)
    }

    @Test func wrapAroundKeepsData() {
        let ring = SPSCRing(capacity: 8, zero: 0)
        for round in 0..<10 {
            let block = (0..<5).map { Float(round * 10 + $0) }
            #expect(block.withUnsafeBufferPointer { ring.write($0) })
            #expect(ring.read(count: 5) == block)
        }
        #expect(ring.droppedTotal == 0)
    }

    @Test func overflowDropsWholeBlockAndCounts() {
        let ring = SPSCRing(capacity: 8, zero: 0)
        let six = [Float](repeating: 1, count: 6)
        #expect(six.withUnsafeBufferPointer { ring.write($0) })
        let four = [Float](repeating: 2, count: 4)
        #expect(!four.withUnsafeBufferPointer { ring.write($0) })
        #expect(ring.droppedTotal == 4)
        #expect(ring.read(count: 8) == six) // unread data was never overwritten
    }

    @Test func readScrubsSlots() {
        let ring = SPSCRing(capacity: 4, zero: 0)
        let a: [Float] = [9, 9, 9, 9]
        _ = a.withUnsafeBufferPointer { ring.write($0) }
        _ = ring.read(count: 4)
        // Publish 4 slots without staging: the consumer must see zeros, not stale audio.
        ring.publish(4)
        #expect(ring.read(count: 4) == [0, 0, 0, 0])
    }

    @Test func concurrentProducerConsumerIntegrity() async {
        let ring = SPSCRing(capacity: 1 << 12, zero: 0)
        let total = 200_000
        let producer = Task.detached {
            var next = 0
            while next < total {
                let n = min(257, total - next)
                let block = (0..<n).map { Float(next + $0) }
                if block.withUnsafeBufferPointer({ ring.write($0) }) {
                    next += n
                } else {
                    // Ring full: the block was dropped (and counted); retry it so the test sees every value.
                    await Task.yield()
                }
            }
        }
        var expected = 0
        var ok = true
        while expected < total {
            let got = ring.read(count: 1000)
            if got.isEmpty { await Task.yield(); continue }
            for v in got {
                if v != Float(expected) { ok = false }
                expected += 1
            }
        }
        await producer.value
        #expect(ok)
        #expect(expected == total)
    }

    @Test func stampedRingPairsBlocks() throws {
        let ring = StampedSampleRing(sampleCapacity: 64, blockCapacity: 4)
        let samples: [Float] = [1, 2, 3, 4, 5, 6]
        #expect(ring.canAccept(sampleCount: 6))
        samples.withUnsafeBufferPointer { ring.samples.stage($0.baseAddress!, count: 6) }
        ring.commit(sampleCount: 6, stamp: BlockStamp(hostTicks: 42, sampleRate: 48_000, frameCount: 3, channelCount: 2))
        let block = try #require(ring.popBlock())
        #expect(block.stamp.hostTicks == 42)
        #expect(block.stamp.sampleCount == 6)
        #expect(block.samples == samples)
        let drained = ring.popBlock() == nil
        #expect(drained)
    }

    @Test func stampedRingRejectsWhenStampsFull() {
        let ring = StampedSampleRing(sampleCapacity: 64, blockCapacity: 1)
        ring.commit(sampleCount: 0, stamp: BlockStamp(hostTicks: 1, sampleRate: 16_000, frameCount: 0, channelCount: 1))
        #expect(!ring.canAccept(sampleCount: 1))
        ring.dropBlock(sampleCount: 1)
        #expect(ring.droppedBlockCount == 1)
    }
}
