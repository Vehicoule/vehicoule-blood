import AVFoundation
import Foundation

// macOS platform external file bookmark probe. Exercises real
// URL.bookmarkData(options: .minimalBookmark) and
// URL(resolvingBookmarkData:options:relativeTo:bookmarkDataIsStale:) on
// generated WAV + UTF-8 book files:
//
//   1. Create bookmarks, resolve them, verify audio/book content.
//   2. Move the files on disk -> prove macOS bookmark data resolves to the
//      moved URL (resolvedURL.path == movedPath).
//   3. Revoke read permission (chmod 0000) -> prove opening the
//      bookmark-resolved URL fails with EACCES -> restore (chmod 0644),
//      create fresh bookmarks, relink and verify.
//
// No UI, no network. Temp files are cleaned up.

let rate = 44100
let frames = rate / 4
let stereo = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                           channels: 2, interleaved: true)!

let bookText = "Chapitre 1 — Sillage et mémoire.\nLigne 日本語 — passage vérifié.\n"

struct ProbeFailure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

func sample(_ frame: Int, _ channel: Int) -> Int16 {
    let t = Double(frame) / Double(rate)
    return Int16((12000 * sin(2 * .pi * (440 + 110 * Double(channel)) * t)).rounded())
}

func writeWav(_ url: URL) throws {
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

func verifyWav(_ url: URL) throws {
    let file = try AVAudioFile(forReading: url)
    guard file.length == frames, file.processingFormat.sampleRate == Double(rate),
          file.processingFormat.channelCount == 2 else { throw ProbeFailure("invalid WAV format") }
}

func verifyBook(_ url: URL) throws {
    let data = try Data(contentsOf: url)
    guard let text = String(data: data, encoding: .utf8), text == bookText else {
        throw ProbeFailure("book content mismatch")
    }
}

func makeBookmark(_ url: URL) throws -> Data {
    try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil,
                         relativeTo: nil)
}

func resolveBookmark(_ data: Data) throws -> (url: URL, stale: Bool) {
    var stale = false
    let url = try URL(resolvingBookmarkData: data, options: .withoutUI,
                      relativeTo: nil, bookmarkDataIsStale: &stale)
    return (url, stale)
}

// The bookmark resolver returns the canonical (symlink-resolved) path while
// the original URL may use a symlinked prefix (/var -> /private/var). Compare
// standardized paths so both sides resolve symlinks identically.
func samePath(_ a: URL, _ b: URL) -> Bool {
    a.standardizedFileURL.path == b.standardizedFileURL.path
}

func expectEACCES(_ url: URL, label: String) throws {
    do {
        _ = try Data(contentsOf: url)
        throw ProbeFailure("\(label): read unexpectedly succeeded")
    } catch let error as NSError {
        // Data(contentsOf:) wraps the POSIX error in NSCocoaErrorDomain; the
        // underlying error carries the real EACCES code.
        let posix = error.userInfo[NSUnderlyingErrorKey] as? NSError ?? error
        guard posix.domain == NSPOSIXErrorDomain, posix.code == Int(EACCES) else {
            throw ProbeFailure("\(label): expected EACCES, got \(error)")
        }
    }
}

func chmod(_ url: URL, _ mode: Int) throws {
    let result = chmod(url.path, mode_t(mode))
    guard result == 0 else {
        throw ProbeFailure("chmod \(mode) failed on \(url.path): \(String(cString: strerror(errno)))")
    }
}

func run() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }

    let movedDir = dir.appendingPathComponent("moved")
    try FileManager.default.createDirectory(at: movedDir, withIntermediateDirectories: false)

    let audioV1 = dir.appendingPathComponent("audio_v1.wav")
    let bookV1 = dir.appendingPathComponent("book_v1.txt")
    let audioV2 = movedDir.appendingPathComponent("audio_v2.wav")
    let bookV2 = movedDir.appendingPathComponent("book_v2.txt")

    // 1. Generate fixtures, create bookmarks, resolve and verify content.
    try writeWav(audioV1)
    try Data(bookText.utf8).write(to: bookV1)

    let audioBookmarkV1 = try makeBookmark(audioV1)
    let bookBookmarkV1 = try makeBookmark(bookV1)

    let (resolvedAudioV1, staleAudioV1) = try resolveBookmark(audioBookmarkV1)
    let (resolvedBookV1, staleBookV1) = try resolveBookmark(bookBookmarkV1)
    guard !staleAudioV1, !staleBookV1 else { throw ProbeFailure("fresh bookmark reported stale") }
    guard samePath(resolvedAudioV1, audioV1) else {
        throw ProbeFailure("audio bookmark resolved to \(resolvedAudioV1.path), expected \(audioV1.path)")
    }
    guard samePath(resolvedBookV1, bookV1) else {
        throw ProbeFailure("book bookmark resolved to \(resolvedBookV1.path), expected \(bookV1.path)")
    }
    try verifyWav(resolvedAudioV1)
    try verifyBook(resolvedBookV1)

    // 2. Move the files on disk -> bookmark data resolves to the moved URL.
    try FileManager.default.moveItem(at: audioV1, to: audioV2)
    try FileManager.default.moveItem(at: bookV1, to: bookV2)

    let (resolvedAudioV2, _) = try resolveBookmark(audioBookmarkV1)
    let (resolvedBookV2, _) = try resolveBookmark(bookBookmarkV1)
    guard samePath(resolvedAudioV2, audioV2) else {
        throw ProbeFailure("moved audio bookmark resolved to \(resolvedAudioV2.path), expected \(audioV2.path)")
    }
    guard samePath(resolvedBookV2, bookV2) else {
        throw ProbeFailure("moved book bookmark resolved to \(resolvedBookV2.path), expected \(bookV2.path)")
    }
    try verifyWav(resolvedAudioV2)
    try verifyBook(resolvedBookV2)

    // 3. Revoke read permission (chmod 0000) -> opening the bookmark-resolved
    //    URL fails with EACCES. Restore (chmod 0644), create fresh bookmarks,
    //    relink and verify.
    try chmod(audioV2, 0o000)
    try chmod(bookV2, 0o000)
    defer {
        try? chmod(audioV2, 0o644)
        try? chmod(bookV2, 0o644)
    }

    let (revokedAudio, _) = try resolveBookmark(audioBookmarkV1)
    let (revokedBook, _) = try resolveBookmark(bookBookmarkV1)
    try expectEACCES(revokedAudio, label: "revoked audio")
    try expectEACCES(revokedBook, label: "revoked book")

    try chmod(audioV2, 0o644)
    try chmod(bookV2, 0o644)

    // Fresh bookmarks after permission restore resolve and read cleanly.
    let audioBookmarkV2 = try makeBookmark(audioV2)
    let bookBookmarkV2 = try makeBookmark(bookV2)
    let (relinkedAudio, staleRelinkedAudio) = try resolveBookmark(audioBookmarkV2)
    let (relinkedBook, staleRelinkedBook) = try resolveBookmark(bookBookmarkV2)
    guard !staleRelinkedAudio, !staleRelinkedBook else {
        throw ProbeFailure("relinked bookmark reported stale")
    }
    guard samePath(relinkedAudio, audioV2), samePath(relinkedBook, bookV2) else {
        throw ProbeFailure("relinked bookmark path mismatch")
    }
    try verifyWav(relinkedAudio)
    try verifyBook(relinkedBook)

    print("PASS macOS bookmark: create, resolve, move-tracking, EACCES revocation, restore, relink")
}

@main
struct Standalone {
    static func main() throws { try run() }
}
