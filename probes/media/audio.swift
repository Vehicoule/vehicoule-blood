import AVFoundation
import Foundation

let rate = 44100
let frames = rate * 2
let stereo = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                           channels: 2, interleaved: true)!

struct ProbeFailure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

// A sweep with distinct left/right channels exposes offsets of whole tone periods.
func sample(_ frame: Int, _ channel: Int) -> Int16 {
    let t = Double(frame) / Double(rate)
    let phase = (440 + 110 * Double(channel)) * t + 60 * t * t
    return Int16((24000 * sin(2 * .pi * phase)).rounded())
}

func writeFixture(_ url: URL) throws {
    let file = try AVAudioFile(forWriting: url, settings: stereo.settings,
                               commonFormat: .pcmFormatInt16, interleaved: true)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: AVAudioFrameCount(frames)),
          let data = buffer.int16ChannelData else { throw ProbeFailure("WAV buffer") }
    buffer.frameLength = buffer.frameCapacity
    for i in 0..<frames {
        for channel in 0..<2 { data[0][2 * i + channel] = sample(i, channel) }
    }
    try file.write(from: buffer)
}

func verify(_ engine: AVAudioEngine, from start: Int, count: Int) throws {
    guard let buffer = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 4096) else {
        throw ProbeFailure("render buffer")
    }
    for offset in stride(from: 0, to: count, by: 4096) {
        let n = AVAudioFrameCount(min(4096, count - offset))
        guard try engine.renderOffline(n, to: buffer) == .success, buffer.frameLength == n,
              let data = buffer.int16ChannelData else { throw ProbeFailure("incomplete render") }
        for i in 0..<Int(n) {
            let frame = start + offset + i
            for channel in 0..<2 {
                let actual = data[0][2 * i + channel]
                if abs(Int(actual) - Int(sample(frame, channel))) > 2 {
                    throw ProbeFailure("sample mismatch at frame \(frame), channel \(channel)")
                }
            }
        }
    }
}

func render(_ url: URL, start: Int, count: Int, seek: Int? = nil, unlink: Bool = false) throws {
    let file = try AVAudioFile(forReading: url)
    guard file.length == frames, file.processingFormat.sampleRate == Double(rate),
          file.processingFormat.channelCount == 2 else { throw ProbeFailure("invalid WAV format") }
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 4096)
    engine.attach(player)
    try engine.connectNode(player, to: engine.mainMixerNode, format: stereo)
    try engine.start()
    defer { engine.stop() }

    func play(from frame: Int) throws {
        player.scheduleSegment(file, startingFrame: AVAudioFramePosition(frame),
                               frameCount: AVAudioFrameCount(frames - frame), at: nil)
        try player.playAudio()
        try verify(engine, from: frame, count: count)
    }
    try play(from: start)
    if let target = seek {
        player.stop()
        try play(from: target)
    }
    if unlink {
        // An open descriptor can survive unlink. Only a fresh open proves path loss.
        try FileManager.default.removeItem(at: url)
        try verify(engine, from: start + count, count: count)
    }
}

func run() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let primary = dir.appendingPathComponent("primary.wav")
    let backup = dir.appendingPathComponent("backup.wav")
    try writeFixture(primary)
    try FileManager.default.copyItem(at: primary, to: backup)
    try render(primary, start: 0, count: frames)
    try render(primary, start: 0, count: 10000, seek: 50000)
    try render(primary, start: 60000, count: 5000, unlink: true)
    guard !FileManager.default.fileExists(atPath: primary.path),
          (try? AVAudioFile(forReading: primary)) == nil else { throw ProbeFailure("source still accessible") }
    try render(backup, start: 70000, count: frames - 70000)
    print("PASS stereo WAV, 88200 frames, seek, reopen, unlink and resume from copy")
}

#if !MEDIA_ADAPTER
@main
struct Standalone {
    static func main() throws { try run() }
}
#endif
