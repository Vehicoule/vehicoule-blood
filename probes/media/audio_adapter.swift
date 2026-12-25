import AVFoundation
import Foundation

// Bounded macOS AVAudioEngine offline verification exposed as a native dylib
// for a Blood driver. Reuses the deterministic sample pattern and offline
// render approach from audio.swift. No UI, no network, no audible output.
// All entry points return a negative error code on failure.

let maxPath: UInt64 = 4096
// Error codes (negative; success is >= 0).
let errNull: Int64 = -1          // null pointer with nonzero length
let errPathTooLong: Int64 = -2   // path exceeds maxPath
let errOpen: Int64 = -3          // cannot open or invalid audio file
let errBounds: Int64 = -5        // requested range exceeds file length
let errRender: Int64 = -6        // offline render failed or sample mismatch
let errExists: Int64 = -7        // fixture target already exists
let errWrite: Int64 = -8         // fixture write failed

struct PathError: Error {
    let code: Int64
}

// MARK: - Path parsing

func parsePath(_ ptr: UnsafePointer<UInt8>?, _ len: UInt64) -> Result<URL, PathError> {
    guard len > 0 else { return .failure(PathError(code: errNull)) }
    guard let p = ptr else { return .failure(PathError(code: errNull)) }
    guard len <= maxPath else { return .failure(PathError(code: errPathTooLong)) }
    let data = Data(bytes: p, count: Int(len))
    guard let str = String(data: data, encoding: .utf8), str.hasPrefix("/"), !data.contains(0) else {
        return .failure(PathError(code: errNull))
    }
    return .success(URL(fileURLWithPath: str))
}

// MARK: - C entry points

@_cdecl("vc_audio_fixture")
public func vcAudioFixture(_ pathPtr: UnsafePointer<UInt8>?, _ pathLen: UInt64) -> Int64 {
    switch parsePath(pathPtr, pathLen) {
    case .failure(let e): return e.code
    case .success(let url):
        if FileManager.default.fileExists(atPath: url.path) { return errExists }
        do {
            let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: temp) }
            try writeFixture(temp)
            try FileManager.default.linkItem(at: temp, to: url)
            return 0
        } catch {
            return errWrite
        }
    }
}

@_cdecl("vc_audio_segment")
public func vcAudioSegment(_ pathPtr: UnsafePointer<UInt8>?, _ pathLen: UInt64,
                    _ startMs: UInt64, _ durationMs: UInt64) -> Int64 {
    switch parsePath(pathPtr, pathLen) {
    case .failure(let e): return e.code
    case .success(let url):
        guard startMs < 2000, durationMs > 0, durationMs <= 2000 - startMs else { return errBounds }
        // Floor both boundaries, so adjacent ranges never skip a sample.
        let first = Int(startMs) * rate / 1000
        let end = Int(startMs + durationMs) * rate / 1000
        do {
            try render(url, start: first, count: end - first)
            return Int64(startMs + durationMs)
        } catch is ProbeFailure {
            return errRender
        } catch {
            return errOpen
        }
    }
}
