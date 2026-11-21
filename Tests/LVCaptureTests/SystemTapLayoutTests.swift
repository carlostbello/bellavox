import LVCore
import Testing
@testable import LVCapture

/// Regression (Neon review #6): with a duplex output device in the aggregate, the sub-device's
/// input buffers precede the tap's. Only the trailing tap buffers may be captured.
@Suite struct SystemTapLayoutTests {
    @Test func tapOnlyInterleavedStereo() {
        #expect(SystemTapIOBlockFactory.tapBufferRange(bufferChannelCounts: [2], tapChannels: 2, tapNonInterleaved: false) == 0..<1)
    }

    @Test func headsetMicPrecedesInterleavedTap() {
        // USB headset: 1-ch mic buffer, then the stereo interleaved tap buffer.
        #expect(SystemTapIOBlockFactory.tapBufferRange(bufferChannelCounts: [1, 2], tapChannels: 2, tapNonInterleaved: false) == 1..<2)
    }

    @Test func headsetMicPrecedesNonInterleavedTap() {
        #expect(SystemTapIOBlockFactory.tapBufferRange(bufferChannelCounts: [1, 1, 1], tapChannels: 2, tapNonInterleaved: true) == 1..<3)
    }

    @Test func mismatchedLayoutIsRejected() {
        #expect(SystemTapIOBlockFactory.tapBufferRange(bufferChannelCounts: [1], tapChannels: 2, tapNonInterleaved: false) == nil)
        #expect(SystemTapIOBlockFactory.tapBufferRange(bufferChannelCounts: [], tapChannels: 2, tapNonInterleaved: true) == nil)
        #expect(SystemTapIOBlockFactory.tapBufferRange(bufferChannelCounts: [2, 2], tapChannels: 2, tapNonInterleaved: true) == nil)
    }
}
