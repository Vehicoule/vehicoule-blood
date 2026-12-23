import Foundation
import CoreText
import CoreGraphics
import PDFKit

// Standalone macOS local book reading probe. Generates an original
// multilingual book, anchors a UTF-8 passage across two CoreText reflows,
// generates a fixed-layout PDF read back through PDFKit, and asserts actual
// content after reopen, resume, source loss and resume from a local copy.
// No display, no network; all files live in a temporary directory.

struct ProbeFailure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

// MARK: - Deterministic original multilingual text

let banks = [
    ["le", "renard", "brun", "saute", "par-dessus", "chien", "paresseux", "forêt", "déjà", "cœur", "été", "voilà"],
    ["日本語", "テキスト", "猫", "窓", "見える", "本", "読む", "駅", "前", "春"],
    ["النص", "العربي", "هنا", "كتاب", "مفيد", "قراءة", "صفحة"],
    ["этот", "текст", "русский", "книга", "чтение", "страница", "окно"],
    ["der", "Fuchs", "springt", "über", "faulen", "Hund", "schön", "grün"],
]

let anchorMarker = "ANCRE"
let anchorSentence = "ANCRE français 日本語 العربية русский 📖 fin."

// Sections cycle through the word banks with coprime strides so the generated
// book is deterministic and mixes scripts within single lines.
func makeBook() -> [String] {
    var sections: [String] = []
    for s in 0..<4 {
        var words: [String] = []
        for i in 0..<30 {
            let bank = banks[(s + i) % banks.count]
            words.append(bank[(s * 3 + i * 7) % bank.count])
        }
        sections.append(words.joined(separator: " "))
    }
    sections[0] += " " + anchorSentence
    return sections
}

// MARK: - Reflowable leg (CoreText)

func reflowLines(_ section: String, width: CGFloat) throws -> [NSRange] {
    let ns = section as NSString
    let attr = NSMutableAttributedString(string: section)
    let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
    attr.addAttribute(kCTFontAttributeName as NSAttributedString.Key, value: font,
                      range: NSRange(location: 0, length: ns.length))
    let setter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
    var fit = CFRange(location: 0, length: 0)
    let size = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil,
        CGSize(width: width, height: CGFloat.greatestFiniteMagnitude), &fit)
    let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: size.height + 2), transform: nil)
    let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
    let lines = CTFrameGetLines(frame) as! [CTLine]
    return lines.map {
        let r = CTLineGetStringRange($0)
        return NSRange(location: r.location, length: r.length)
    }
}

// Lines must tile the whole section: no gap, no overlap, full coverage.
func checkTiling(_ lines: [NSRange], length: Int, width: CGFloat) throws {
    var end = 0
    for line in lines {
        guard line.location == end else {
            throw ProbeFailure("reflow at \(width)pt leaves a gap at \(line.location)")
        }
        end = line.location + line.length
    }
    guard end == length else { throw ProbeFailure("reflow at \(width)pt stops at \(end) of \(length)") }
}

// Concatenate the parts of the anchored range covered by each line, in order.
func extract(_ section: NSString, lines: [NSRange], range: NSRange) -> (text: String, span: Int) {
    var text = ""
    var span = 0
    for line in lines {
        if let inter = line.intersection(range), inter.length > 0 {
            text += section.substring(with: inter)
            span += 1
        }
    }
    return (text, span)
}

// Widths of the UTF-8 sequences in a string, to prove multibyte coverage.
func utf8Widths(_ s: String) -> Set<Int> {
    let bytes = Array(s.utf8)
    var widths: Set<Int> = []
    var i = 0
    while i < bytes.count {
        let b = bytes[i]
        let w = b < 0x80 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4
        widths.insert(w)
        i += w
    }
    return widths
}

// Map a UTF-8 byte offset range back to UTF-16 units, rejecting non-boundary
// offsets the way a content adapter must.
func utf16Range(data: Data, byteStart: Int, byteEnd: Int) throws -> NSRange {
    guard let head = String(data: data.prefix(byteStart), encoding: .utf8),
          let full = String(data: data.prefix(byteEnd), encoding: .utf8) else {
        throw ProbeFailure("byte offset \(byteStart) is not a UTF-8 boundary")
    }
    return NSRange(location: head.utf16.count, length: full.utf16.count - head.utf16.count)
}

// MARK: - Fixed-layout leg (PDFKit)

enum Script { case latin, cjk, arabic, cyrillic, emoji, other }

func script(of scalar: UnicodeScalar) -> Script {
    let v = scalar.value
    if v < 0x80 { return .latin }
    if (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xFF00...0xFFEF).contains(v) { return .cjk }
    if (0x0600...0x06FF).contains(v) { return .arabic }
    if (0x0400...0x04FF).contains(v) { return .cyrillic }
    if v > 0xFFFF { return .emoji }
    if (0x80...0x24F).contains(v) { return .latin }
    return .other
}

func fontName(_ script: Script) -> String {
    switch script {
    case .latin: return "Helvetica"
    case .cjk: return "Hiragino Sans"
    case .arabic: return "Geeza Pro"
    case .cyrillic, .other: return "Arial"
    case .emoji: return "Apple Color Emoji"
    }
}

// One attributed string per fixed line, with an embedded font per script so
// every glyph stays extractable after the PDF is reopened.
func attributed(_ line: String, size: CGFloat) -> NSAttributedString {
    let attr = NSMutableAttributedString(string: line)
    var start = 0, pos = 0
    var current: Script?
    for scalar in line.unicodeScalars {
        let s = script(of: scalar)
        if current == nil || s != current! {
            if let c = current {
                let font = CTFontCreateWithName(fontName(c) as CFString, size, nil)
                attr.addAttribute(kCTFontAttributeName as NSAttributedString.Key, value: font,
                                  range: NSRange(location: start, length: pos - start))
            }
            current = s
            start = pos
        }
        pos += scalar.value > 0xFFFF ? 2 : 1
    }
    if let c = current {
        let font = CTFontCreateWithName(fontName(c) as CFString, size, nil)
        attr.addAttribute(kCTFontAttributeName as NSAttributedString.Key, value: font,
                          range: NSRange(location: start, length: pos - start))
    }
    return attr
}

// Fixed pagination: greedy word wrap at a fixed UTF-16 budget, independent of
// font metrics, so page indices stay stable like a fixed-layout edition.
func fixedWrap(_ section: String, maxUnits: Int) -> [String] {
    var lines: [String] = []
    var current = ""
    for word in section.split(separator: " ") {
        let w = String(word)
        if !current.isEmpty && current.utf16.count + 1 + w.utf16.count > maxUnits {
            lines.append(current)
            current = w
        } else {
            current = current.isEmpty ? w : current + " " + w
        }
    }
    if !current.isEmpty { lines.append(current) }
    return lines
}

let pageWidth = 240.0, pageHeight = 320.0
let marginX = 18.0, topY = pageHeight - 24, leading = 13.0, fontSize = 10.0
let linesPerPage = Int((topY - 20) / leading)
let marker = "MARQUEURPOSITION"
let markerLineIndex = 3

// PDFKit exposes no public API to draw text into a new page, so the content
// stream is emitted with CoreGraphics at fixed origins; PDFKit writes the
// document and reads it back for every assertion below.
func writePDF(_ url: URL, lines: [String]) throws -> Int {
    let data = NSMutableData()
    var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
    guard let consumer = CGDataConsumer(data: data),
          let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
        throw ProbeFailure("PDF context")
    }
    var pageLines: [String] = []
    var pages = 0
    func flush() throws {
        if pageLines.isEmpty { return }
        ctx.beginPage(mediaBox: nil)
        var y = topY
        for line in pageLines {
            let ctLine = CTLineCreateWithAttributedString(attributed(line, size: fontSize) as CFAttributedString)
            ctx.textPosition = CGPoint(x: marginX, y: y)
            CTLineDraw(ctLine, ctx)
            y -= leading
        }
        ctx.endPage()
        pages += 1
        pageLines.removeAll()
    }
    for line in lines {
        pageLines.append(line)
        if pageLines.count == linesPerPage { try flush() }
    }
    try flush()
    ctx.closePDF()
    guard let document = PDFDocument(data: data as Data) else { throw ProbeFailure("PDFKit rejects generated data") }
    document.write(to: url)
    return pages
}

func words(_ s: String) -> [String] {
    s.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }).map { String($0) }
}

func wordCounts(_ ws: [String]) -> [String: Int] {
    var counts: [String: Int] = [:]
    for w in ws { counts[w, default: 0] += 1 }
    return counts
}

// Extraction reorders mixed-direction runs, so content is compared as an
// exact per-page word multiset rather than an ordered substring.
func pageContentMatches(_ page: PDFPage, _ expected: [String]) -> Bool {
    wordCounts(words(page.string ?? "")) == wordCounts(expected.flatMap { words($0) })
}

// Reopen a PDF and assert structure, per-page content and the fixed position
// of the marker line.
func verifyPDF(_ url: URL, expectedPages: [[String]]) throws {
    guard let document = PDFDocument(url: url) else { throw ProbeFailure("PDFKit cannot reopen \(url.lastPathComponent)") }
    guard document.pageCount == expectedPages.count else {
        throw ProbeFailure("page count \(document.pageCount), expected \(expectedPages.count)")
    }
    for p in 0..<document.pageCount {
        guard let page = document.page(at: p) else { throw ProbeFailure("missing page \(p)") }
        let box = page.bounds(for: .mediaBox)
        guard abs(box.width - pageWidth) < 0.5 && abs(box.height - pageHeight) < 0.5 else {
            throw ProbeFailure("page \(p) bounds \(box)")
        }
        guard pageContentMatches(page, expectedPages[p]) else {
            throw ProbeFailure("page \(p) content mismatch")
        }
    }
    // The marker line must sit at its fixed origin on page 0.
    guard let page0 = document.page(at: 0), let s0 = page0.string,
          let range = s0.range(of: marker) else { throw ProbeFailure("marker not extractable") }
    guard let selection = page0.selection(for: NSRange(range, in: s0)) else { throw ProbeFailure("marker selection") }
    let bounds = selection.bounds(for: page0)
    let baseline = topY - CGFloat(markerLineIndex) * leading
    guard abs(bounds.minX - marginX) < 2 && baseline > bounds.minY - 2 && baseline < bounds.maxY + 2 else {
        throw ProbeFailure("marker at \(bounds), expected x \(marginX) baseline \(baseline)")
    }
    // Selecting the fixed rect of the marker line returns its own text.
    let rect = CGRect(x: marginX - 2, y: baseline - 3, width: pageWidth - 2 * marginX + 4, height: 12)
    guard let atRect = page0.selection(for: rect), words(atRect.string ?? "") == [marker] else {
        throw ProbeFailure("fixed rect does not select the marker line")
    }
}

// MARK: - Probe

func run() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fm = FileManager.default

    let book = makeBook()
    let bookText = book.joined(separator: "\n")

    // --- Reflowable leg: UTF-8 passage anchored across two CoreText reflows ---
    let primary = dir.appendingPathComponent("book.txt")
    let backup = dir.appendingPathComponent("copy.txt")
    try Data(bookText.utf8).write(to: primary)

    // Reopen: a fresh read must return the exact generated bytes.
    let reopened = try Data(contentsOf: primary)
    guard reopened == Data(bookText.utf8) else { throw ProbeFailure("reopen changed the book bytes") }

    let section = book[0]
    let ns = section as NSString
    let markerRange = ns.range(of: anchorMarker)
    guard markerRange.location != NSNotFound else { throw ProbeFailure("anchor missing") }
    let anchor = NSRange(location: markerRange.location, length: ns.length - markerRange.location)
    let anchorText = ns.substring(with: anchor)
    // The anchor must exercise 2-, 3- and 4-byte UTF-8 sequences.
    guard utf8Widths(anchorText).isSuperset(of: [2, 3, 4]) else {
        throw ProbeFailure("anchor lacks multibyte UTF-8")
    }
    let sectionData = Data(section.utf8)
    let byteStart = sectionData.count - Data(anchorText.utf8).count
    let byteEnd = sectionData.count

    let narrow = try reflowLines(section, width: 140)
    let wide = try reflowLines(section, width: 640)
    try checkTiling(narrow, length: ns.length, width: 140)
    try checkTiling(wide, length: ns.length, width: 640)
    guard narrow.count != wide.count else { throw ProbeFailure("both reflows broke identically") }

    let (narrowText, narrowSpan) = extract(ns, lines: narrow, range: anchor)
    let (wideText, wideSpan) = extract(ns, lines: wide, range: anchor)
    guard narrowText == anchorText && wideText == anchorText else {
        throw ProbeFailure("anchored passage changed across reflows")
    }
    guard narrowSpan >= 2 && wideSpan < narrowSpan else {
        throw ProbeFailure("anchor spans \(narrowSpan) and \(wideSpan) lines, expected a reflow difference")
    }

    // Resume from the persisted UTF-8 byte offset alone, at the other reflow.
    let resumedRange = try utf16Range(data: sectionData, byteStart: byteStart, byteEnd: byteEnd)
    guard resumedRange == anchor else { throw ProbeFailure("byte offset does not map back to the anchor") }
    let (resumedText, _) = extract(ns, lines: wide, range: resumedRange)
    guard resumedText == anchorText else { throw ProbeFailure("resume changed the anchored passage") }

    // Loss + copy: an open descriptor survives unlink, a fresh open does not.
    let handle = try FileHandle(forReadingFrom: primary)
    defer { try? handle.close() }
    try fm.copyItem(at: primary, to: backup)
    try fm.removeItem(at: primary)
    guard try handle.readToEnd() == reopened else { throw ProbeFailure("open descriptor lost content after unlink") }
    guard (try? Data(contentsOf: primary)) == nil else { throw ProbeFailure("lost source still readable") }
    let copied = try Data(contentsOf: backup)
    guard copied == reopened else { throw ProbeFailure("copy changed the book bytes") }
    guard let copiedBook = String(data: copied, encoding: .utf8),
          let copiedSection = copiedBook.split(separator: "\n").first.map(String.init) else {
        throw ProbeFailure("copy is not valid UTF-8")
    }
    let copiedData = Data(copiedSection.utf8)
    let copiedRange = try utf16Range(data: copiedData, byteStart: byteStart, byteEnd: byteEnd)
    let copiedNS = copiedSection as NSString
    let copiedLines = try reflowLines(copiedSection, width: 640)
    let (copiedText, _) = extract(copiedNS, lines: copiedLines, range: copiedRange)
    guard copiedText == anchorText else { throw ProbeFailure("resume from copy changed the anchored passage") }

    // --- Fixed-layout leg: generated PDF read back through PDFKit ---
    let pdfPrimary = dir.appendingPathComponent("book.pdf")
    let pdfBackup = dir.appendingPathComponent("copy.pdf")
    var lines = book.flatMap { fixedWrap($0, maxUnits: 34) }
    lines.insert(marker, at: markerLineIndex)
    let expectedPages = stride(from: 0, to: lines.count, by: linesPerPage).map {
        Array(lines[$0..<min($0 + linesPerPage, lines.count)])
    }
    let pages = try writePDF(pdfPrimary, lines: lines)
    guard pages == expectedPages.count else { throw ProbeFailure("wrote \(pages) pages, expected \(expectedPages.count)") }

    // Reopen and assert actual content and fixed positions.
    try verifyPDF(pdfPrimary, expectedPages: expectedPages)

    // Resume at a persisted page index after a fresh reopen.
    let resumePage = expectedPages.count - 1
    guard let reopenedDoc = PDFDocument(url: pdfPrimary), let lastPage = reopenedDoc.page(at: resumePage) else {
        throw ProbeFailure("cannot resume page \(resumePage)")
    }
    guard pageContentMatches(lastPage, expectedPages[resumePage]) else {
        throw ProbeFailure("resumed page content mismatch")
    }

    // Loss + copy: the lost path must fail to open, the copy must resume.
    try fm.copyItem(at: pdfPrimary, to: pdfBackup)
    try fm.removeItem(at: pdfPrimary)
    guard PDFDocument(url: pdfPrimary) == nil else { throw ProbeFailure("lost PDF still opens") }
    try verifyPDF(pdfBackup, expectedPages: expectedPages)
    guard let copiedDoc = PDFDocument(url: pdfBackup), let copiedPage = copiedDoc.page(at: resumePage) else {
        throw ProbeFailure("cannot resume page \(resumePage) from copy")
    }
    guard pageContentMatches(copiedPage, expectedPages[resumePage]) else {
        throw ProbeFailure("resumed page from copy mismatch")
    }

    print("PASS multilingual book, UTF-8 anchor across two CoreText reflows, fixed-layout PDF via PDFKit, reopen, resume, loss and copy")
}

#if !MEDIA_ADAPTER
@main
struct Standalone {
    static func main() throws { try run() }
}
#endif
