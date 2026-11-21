import AVFAudio
import AVFoundation
import Foundation
import LVCore

/// Owns one `AVAudioEngine` whose input-node tap copies device-format blocks into a
/// `StampedSampleRing`. Not thread-safe: owned by one actor.
final class MicrophoneEngineHost {
    let engine = AVAudioEngine()
    private var tapInstalled = false

    deinit {
        stop()
    }

    /// Starts the engine and returns the ring the tap writes into.
    func start(ringSeconds: Double = 4) throws -> StampedSampleRing {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.noInputDevice }
        let ring = StampedSampleRing.sized(sampleRate: format.sampleRate, channels: Int(format.channelCount), seconds: ringSeconds)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: MicrophoneTapFactory.makeTapBlock(ring: ring))
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw CaptureError.engineStartFailed(status: Int32(truncatingIfNeeded: (error as NSError).code))
        }
        return ring
    }

    func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
    }

    /// Microphone authorization; prompts once when undetermined.
    static func ensureMicrophonePermission() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted { throw CaptureError.microphonePermissionDenied }
        default:
            throw CaptureError.microphonePermissionDenied
        }
    }
}

/// Builds tap blocks in a nonisolated context so the closure carries no actor isolation (an
/// actor-isolated closure invoked on the audio thread would trap under Swift 6 runtime checks).
enum MicrophoneTapFactory {
    /// The tap block only copies samples into the preallocated ring and stamps the block's host
    /// time. No allocation, locks, logging or dispatch. (`installTap` blocks are not on the true
    /// real-time I/O thread, but we keep them minimal anyway.)
    static func makeTapBlock(ring: StampedSampleRing) -> AVAudioNodeTapBlock {
        return { buffer, when in
            let frames = Int(buffer.frameLength)
            guard frames > 0, let data = buffer.floatChannelData else { return }
            let format = buffer.format
            let channels = Int(format.channelCount)
            guard channels > 0, channels <= Int(UInt16.max) else { return }
            let interleaved = format.isInterleaved
            let total = frames * channels
            guard ring.canAccept(sampleCount: total) else {
                ring.dropBlock(sampleCount: total)
                return
            }
            if interleaved {
                ring.samples.stage(data[0], count: total, offset: 0)
            } else {
                for c in 0..<channels {
                    ring.samples.stage(data[c], count: frames, offset: c * frames)
                }
            }
            let stamp = BlockStamp(
                hostTicks: when.isHostTimeValid ? when.hostTime : 0,
                sampleRate: format.sampleRate,
                frameCount: UInt32(truncatingIfNeeded: frames),
                channelCount: UInt16(truncatingIfNeeded: channels),
                flags: interleaved ? BlockStamp.interleavedFlag : 0
            )
            ring.commit(sampleCount: total, stamp: stamp)
        }
    }
}
