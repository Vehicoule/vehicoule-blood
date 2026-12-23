import Foundation
import CoreText
import CoreGraphics
import PDFKit

// macOS book adapter dylib callable from Blood. Exposes two C entry points:
//
//   int64_t vc_book_fixture(const uint8_t *dir, uint64_t dir_len)
//       Creates book.txt and book.pdf exclusively inside the supplied empty
//       directory. Returns the UTF-8 byte offset of the anchor passage within
//       the first section, or a negative code on failure.
//
//   int64_t vc_book_resume(const uint8_t *dir, uint64_t dir_len,
//                          uint64_t kind, uint64_t position)
//       Verifies actual content at the supplied position. kind 0 treats
//       position as a UTF-8 byte offset within the first section of book.txt
//       and reflows at a wider width than the standalone probe, proving the
//       offset survives layout change. kind 1 treats position as a zero-based
//       PDF page index and checks page content through PDFKit. Returns 0 on
//       success, negative on failure.
//
func anchorByteOffset() -> Int? {
    let section = makeBook()[0]
    let ns = section as NSString
    let markerRange = ns.range(of: anchorMarker)
    guard markerRange.location != NSNotFound else { return nil }
    let anchorText = ns.substring(from: markerRange.location)
    return Data(section.utf8).count - Data(anchorText.utf8).count
}

func fixtureLines() -> [String] {
    let book = makeBook()
    var lines = book.flatMap { fixedWrap($0, maxUnits: 34) }
    lines.insert(marker, at: markerLineIndex)
    return lines
}

func expectedPDFPages() -> [[String]] {
    let lines = fixtureLines()
    return stride(from: 0, to: lines.count, by: linesPerPage).map {
        Array(lines[$0..<min($0 + linesPerPage, lines.count)])
    }
}

// Wider than both reflow widths in books.swift (140 and 640), proving the
// UTF-8 offset is stable across layout change.
let resumeReflowWidth = 800.0

// MARK: - C ABI

@_cdecl("vc_book_fixture")
public func vc_book_fixture(_ dirPtr: UnsafePointer<UInt8>?, _ dirLen: UInt64) -> Int64 {
    guard let dirPtr = dirPtr, dirLen > 0, dirLen < 4096 else { return -1 }
    let dirData = Data(bytes: dirPtr, count: Int(dirLen))
    guard let dirPath = String(data: dirData, encoding: .utf8), dirPath.hasPrefix("/"), !dirPath.utf8.contains(0) else { return -2 }
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: dirPath, isDirectory: &isDir), isDir.boolValue else { return -3 }
    guard let contents = try? fm.contentsOfDirectory(atPath: dirPath), contents.isEmpty else { return -4 }
    guard let byteStart = anchorByteOffset() else { return -5 }

    let dir = URL(fileURLWithPath: dirPath)
    do {
        let book = makeBook()
        let bookText = book.joined(separator: "\n")
        try Data(bookText.utf8).write(to: dir.appendingPathComponent("book.txt"))
        _ = try writePDF(dir.appendingPathComponent("book.pdf"), lines: fixtureLines())
        return Int64(byteStart)
    } catch {
        return -6
    }
}

@_cdecl("vc_book_resume")
public func vc_book_resume(_ dirPtr: UnsafePointer<UInt8>?, _ dirLen: UInt64,
                           _ kind: UInt64, _ position: UInt64) -> Int64 {
    guard let dirPtr = dirPtr, dirLen > 0, dirLen < 4096 else { return -1 }
    let dirData = Data(bytes: dirPtr, count: Int(dirLen))
    guard let dirPath = String(data: dirData, encoding: .utf8), dirPath.hasPrefix("/"), !dirPath.utf8.contains(0) else { return -2 }
    let dir = URL(fileURLWithPath: dirPath)

    switch kind {
    case 0:
        return resumeText(dir: dir, byteOffset: position)
    case 1:
        return resumePDF(dir: dir, pageIndex: position)
    default:
        return -3
    }
}

// Kind 0: the supplied UTF-8 byte offset must land on the anchor passage in
// the first section of book.txt, and a fresh CoreText reflow at a wider width
// must still extract the exact anchor text from that offset.
func resumeText(dir: URL, byteOffset: UInt64) -> Int64 {
    let txtURL = dir.appendingPathComponent("book.txt")
    guard let data = try? Data(contentsOf: txtURL) else { return -10 }
    guard let bookText = String(data: data, encoding: .utf8) else { return -11 }
    let sections = bookText.split(separator: "\n").map(String.init)
    guard !sections.isEmpty else { return -12 }

    let expected = makeBook()
    guard sections[0] == expected[0] else { return -13 }
    guard let expectedStart = anchorByteOffset() else { return -14 }
    guard byteOffset == UInt64(expectedStart) else { return -15 }

    let section = sections[0]
    let ns = section as NSString
    let sectionData = Data(section.utf8)
    let markerRange = ns.range(of: anchorMarker)
    guard markerRange.location != NSNotFound else { return -16 }
    let anchorText = ns.substring(from: markerRange.location)

    do {
        let lines = try reflowLines(section, width: resumeReflowWidth)
        let range = try utf16Range(data: sectionData, byteStart: Int(byteOffset), byteEnd: sectionData.count)
        let (text, _) = extract(ns, lines: lines, range: range)
        guard text == anchorText else { return -17 }
        return 0
    } catch {
        return -18
    }
}

// Kind 1: the supplied zero-based page index must exist in book.pdf and the
// page content must match the deterministic fixture pagination.
func resumePDF(dir: URL, pageIndex: UInt64) -> Int64 {
    let pdfURL = dir.appendingPathComponent("book.pdf")
    guard let document = PDFDocument(url: pdfURL) else { return -20 }
    let expected = expectedPDFPages()
    guard pageIndex < UInt64(expected.count) else { return -21 }
    guard Int(pageIndex) < document.pageCount else { return -22 }
    guard let page = document.page(at: Int(pageIndex)) else { return -23 }
    guard pageContentMatches(page, expected[Int(pageIndex)]) else { return -24 }
    return 0
}
