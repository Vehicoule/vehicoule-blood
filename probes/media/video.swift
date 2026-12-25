import AVFoundation
import Foundation

let width = 64
let height = 64
let fps: Int32 = 30
let frameCount = 90

struct ProbeFailure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

// Each frame is a solid color derived deterministically from its index.
// Values stay within [32, 223] to avoid clipping in the limited YUV range.
// Coprime multipliers make consecutive frames visually distinct.
func color(forFrame i: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
    (
        UInt8(32 + (i * 67 + 31) % 192),
        UInt8(32 + (i * 101 + 47) % 192),
        UInt8(32 + (i * 137 + 59) % 192)
    )
}

func frameTime(_ i: Int) -> CMTime {
    CMTime(value: Int64(i), timescale: fps)
}

func fill(_ buffer: CVPixelBuffer, with color: (r: UInt8, g: UInt8, b: UInt8)) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    let ptr = base.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
        for x in 0..<width {
            let offset = y * bytesPerRow + x * 4
            ptr[offset] = color.b
            ptr[offset + 1] = color.g
            ptr[offset + 2] = color.r
            ptr[offset + 3] = 255
        }
    }
}

func writeFixture(_ url: URL) async throws {
    let writer = try AVAssetWriter(url: url, fileType: .mov)
    let settings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.proRes4444,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
    try writer.start()
    writer.startSession(atSourceTime: .zero)
    for index in 0..<frameCount {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer else { throw ProbeFailure("pixel buffer allocation") }
        fill(buffer, with: color(forFrame: index))
        try await receiver.append(CVReadOnlyPixelBuffer(unsafeBuffer: buffer), with: frameTime(index))
    }
    writer.endSession(atSourceTime: frameTime(frameCount))
    receiver.finish()
    await writer.finishWriting()
    guard writer.status == .completed else { throw ProbeFailure("writer failed") }
}

func centerColor(_ sampleBuffer: CMSampleBuffer) throws -> (r: UInt8, g: UInt8, b: UInt8) {
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
        throw ProbeFailure("no pixel buffer")
    }
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
        throw ProbeFailure("no base address")
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    let ptr = base.assumingMemoryBound(to: UInt8.self)
    let offset = (height / 2) * bytesPerRow + (width / 2) * 4
    return (ptr[offset + 2], ptr[offset + 1], ptr[offset])
}

func verifySample(_ sampleBuffer: CMSampleBuffer, at index: Int) throws {
    let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    guard CMTimeCompare(time, frameTime(index)) == 0 else {
        throw ProbeFailure("timestamp at frame \(index): got \(time), expected \(frameTime(index))")
    }
    let actual = try centerColor(sampleBuffer)
    let expected = color(forFrame: index)
    // RGB→YUV→RGB round-trip shifts colors by up to ~48 total across channels.
    // Timestamps catch ordering and seek errors; this threshold catches gross
    // content corruption while accommodating codec color conversion.
    let distance = abs(Int(actual.r) - Int(expected.r))
                 + abs(Int(actual.g) - Int(expected.g))
                 + abs(Int(actual.b) - Int(expected.b))
    guard distance <= 64 else {
        throw ProbeFailure("color at frame \(index): got (\(actual.r),\(actual.g),\(actual.b)), expected (\(expected.r),\(expected.g),\(expected.b)), distance \(distance)")
    }
}

// Return the end timestamp of the last sample actually decoded.
@discardableResult
func verify(_ url: URL, from start: Int, to end: Int, unlinkAt: Int? = nil) async throws -> CMTime {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw ProbeFailure("missing video track")
    }
    // Uncompressed output may omit duration. This fixture has a constant frame rate.
    let frameDuration = try await track.load(.minFrameDuration)
    guard frameDuration == frameTime(1) else { throw ProbeFailure("unexpected fixture frame rate") }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    let provider = reader.outputProvider(for: output)
    reader.timeRange = CMTimeRange(start: frameTime(start), end: frameTime(end))
    try reader.start()
    defer { reader.cancelReading() }
    var next = CMTime.invalid
    for i in start..<end {
        if i == unlinkAt { try FileManager.default.removeItem(at: url) }
        guard let sample = try await provider.next() else { throw ProbeFailure("short read at frame \(i)") }
        next = try sample.withUnsafeSampleBuffer { buffer in
            try verifySample(buffer, at: i)
            let duration = CMSampleBufferGetDuration(buffer)
            return CMSampleBufferGetPresentationTimeStamp(buffer) + (duration.isNumeric ? duration : frameDuration)
        }
    }
    guard next == frameTime(end) else { throw ProbeFailure("invalid end \(next) expected \(frameTime(end))") }
    return next
}

func checkpoint(_ path: URL, _ argument: String) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
    process.arguments = [path.path, argument]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw ProbeFailure("Blood checkpoint failed") }
    return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

func run() async throws {
    guard CommandLine.arguments.count == 2 else { throw ProbeFailure("expected Blood executable") }
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let primary = dir.appendingPathComponent("primary.mov")
    let backup = dir.appendingPathComponent("backup.mov")
    let database = dir.appendingPathComponent("checkpoint.db")
    try await writeFixture(primary)
    try fm.copyItem(at: primary, to: backup)
    try await verify(primary, from: 0, to: frameCount)
    try await verify(primary, from: 45, to: 65)
    // Non-integral millisecond boundary. Round back to the nearest frame.
    let next = try await verify(primary, from: 60, to: 80, unlinkAt: 70)
    guard !fm.fileExists(atPath: primary.path),
          (try? await verify(primary, from: 80, to: 81)) == nil else {
        throw ProbeFailure("source still accessible")
    }
    let ms = next.convertScale(1000, method: .roundHalfAwayFromZero).value
    _ = try checkpoint(database, String(ms))
    guard let restored = Int64(try checkpoint(database, "resume")), restored == ms else {
        throw ProbeFailure("checkpoint changed position")
    }
    let time = CMTime(value: restored, timescale: 1000).convertScale(fps, method: .roundHalfAwayFromZero)
    guard time == next else { throw ProbeFailure("incorrect resume frame") }
    try await verify(backup, from: Int(time.value), to: frameCount)
    print("PASS ProRes, 90 frames, seek, unlink, Blood restart and copy resume at frame \(time.value)")
}

do { try await run() } catch {
    fputs("FAIL video: \(error)\n", stderr)
    exit(1)
}
