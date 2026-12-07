// swift Scripts/make-pause-meeting.swift /tmp/pause-audio
import AVFoundation
import Foundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let rate = 16_000
var tracks = Array(repeating: [Int16](repeating: 0, count: 180 * rate), count: 2)
var script = Array(repeating: [String](), count: 2)

func run(_ path: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

func clip(_ track: Int, _ time: Int, _ voice: String, _ speed: Int = 185, uninterrupted: Bool = false, _ text: String) throws {
    let aiff = folder.appendingPathComponent("clip.aiff")
    let wav = folder.appendingPathComponent("clip.wav")
    defer { for file in [aiff, wav] { try? FileManager.default.removeItem(at: file) } }
    try run("/usr/bin/say", ["-v", voice, "-r", String(speed), "-o", aiff.path, text])
    try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path])
    let file = try AVAudioFile(forReading: wav, commonFormat: .pcmFormatInt16, interleaved: false)
    let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: pcm)
    let start = time * rate
    let rendered = Array(UnsafeBufferPointer(start: pcm.int16ChannelData![0], count: Int(pcm.frameLength)))
    let samples = uninterrupted ? shortenBreaths(rendered) : rendered
    guard start + samples.count <= tracks[track].count,
          tracks[track][start..<(start + samples.count)].allSatisfy({ $0 == 0 }) else {
        throw CocoaError(.fileWriteOutOfSpace)
    }
    tracks[track].replaceSubrange(start..<(start + samples.count), with: samples)
    script[track].append(text)
}

// Shorten gaps and breaths in the fast monologue to stress hard cuts without
// changing the script or adding a noise bed.
func shortenBreaths(_ samples: [Int16]) -> [Int16] {
    let frame = rate / 50
    let energies = stride(from: 0, to: samples.count, by: frame).map { start in
        let window = samples[start..<min(samples.count, start + frame)]
        return window.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(window.count)
    }
    let ceiling = energies.sorted()[energies.count * 4 / 5] / 8
    var shortened: [Int16] = []
    var index = 0
    while index < energies.count {
        let start = index
        if energies[index] < ceiling {
            while index < energies.count && energies[index] < ceiling { index += 1 }
        } else {
            index += 1
        }
        let first = start * frame
        let end = min(samples.count, index * frame)
        if index - start >= 6 {
            shortened += samples[first..<(first + frame)]
            shortened += samples[(end - frame)..<end]
        } else {
            shortened += samples[first..<end]
        }
    }
    return shortened
}

try clip(0, 1, "Samantha", 185, "We need to confirm the release date before we invite anyone to the workshop.")
try clip(1, 6, "Daniel", 185, "I can check the schedule this afternoon. The testing group is expecting a draft by Friday.")
try clip(0, 15, "Samantha", 185, "Please send them the short draft first. We can revise the longer guide next week.")
try clip(1, 19, "Karen", 185, "The team has already reviewed the outline. They asked for a few examples to demonstrate the new tool.")
try clip(0, 28, "Samantha", 185, "Great, I will prepare the example with the map and the budget.")
try clip(1, 33, "Daniel", 185, "Let's leave enough time for questions near the end. I would like to hear what the group thinks.")
try clip(0, 41, "Samantha", 185, "Here is my plan for splitting up the rest of the work.")
try clip(1, 46, "Karen", 265, uninterrupted: true, "The first group will review the notes from the planning session and write down every item that needs an owner and then they will compare their list with the calendar so the people responsible for each decision can see how much time they have to collect the information they need and if something looks like it might be delayed they can ask the next group to take a smaller part of the work while we wait for the rest of the material to arrive from the other people who volunteered to help.")
try clip(0, 56, "Samantha", 185, "I can take the first example and the opening slide if that helps.")
try clip(1, 79, "Daniel", 185, "We still have an open question about the location. Has anyone checked the smaller room?")
try clip(0, 86, "Samantha", 185, "I walked past it yesterday. The screen works and there are enough chairs for everyone.")
try clip(1, 95, "Karen", 185, "The layout will be easier to use if the tables stay against the wall.")
try clip(0, 103, "Samantha", 185, "I will talk with the staff in the morning. They can help us move the extra chairs.")
try clip(1, 110, "Daniel", 185, "We should also offer the session online for anyone who cannot travel.")
try clip(0, 119, "Samantha", 185, "I tested the online setup last week. It seems to work well enough for a small group.")
try clip(1, 124, "Karen", 185, "Send me the address when it is ready. I can add it to the calendar and the reminder.")
try clip(0, 134, "Samantha", 185, "Please ask about the projector as well. We might want to put the budget on the screen.")
try clip(1, 142, "Daniel", 185, "I will bring a spare cable and a printed copy of the agenda.")
try clip(0, 152, "Samantha", 185, "Let's get together one more time tomorrow to check that we have covered everything.")
try clip(1, 157, "Karen", 185, "I have time after lunch. We can use the same meeting link if that works.")
try clip(0, 167, "Samantha", 185, "That works for me. Thanks for making time to help with the workshop.")
try clip(1, 174, "Daniel", 185, "Thanks everyone. I will talk to you all tomorrow.")

for (index, name) in ["mic", "system"].enumerated() {
    try tracks[index].withUnsafeBytes { try Data($0).write(to: folder.appendingPathComponent(name + ".s16")) }
    try script[index].joined(separator: "\n").write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
}
