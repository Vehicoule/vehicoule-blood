package org.vehicoule.mediacheck;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.pdf.PdfDocument;
import android.graphics.pdf.PdfRenderer;
import android.os.ParcelFileDescriptor;
import android.text.Layout;
import android.text.StaticLayout;
import android.text.TextPaint;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * Standalone Android local book reading probe. Generates an original
 * multilingual book, anchors a UTF-8 passage across two StaticLayout
 * reflows, generates a fixed-layout PDF through PdfDocument read back
 * through PdfRenderer, and asserts actual content from offline copies
 * after the originals are deleted. No display, no network; all files
 * live in the caller-supplied directory. Minimum API 28.
 */
public final class BookCheck {

    private BookCheck() {}

    // Deterministic original multilingual text: sections cycle through the
    // word banks with coprime strides so scripts mix within single lines.
    private static final String[][] BANKS = {
        {"le", "renard", "brun", "saute", "par-dessus", "chien", "paresseux", "forêt", "déjà", "cœur", "été", "voilà"},
        {"日本語", "テキスト", "猫", "窓", "見える", "本", "読む", "駅", "前", "春"},
        {"النص", "العربي", "هنا", "كتاب", "مفيد", "قراءة", "صفحة"},
        {"этот", "текст", "русский", "книга", "чтение", "страница", "окно"},
        {"der", "Fuchs", "springt", "über", "faulen", "Hund", "schön", "grün"},
    };
    private static final String ANCHOR_MARKER = "ANCRE";
    private static final String EMOJI = "📖";
    private static final String ANCHOR_SENTENCE =
            "ANCRE français 日本語 العربية русский " + EMOJI + " fin.";

    // Fixed-layout PDF geometry, in PostScript points (1/72 inch), with the
    // page canvas origin at the top left corner.
    private static final int PAGE_WIDTH = 240;
    private static final int PAGE_HEIGHT = 320;
    private static final int MARGIN_X = 18;
    private static final int FIRST_BASELINE = 24;
    private static final int LEADING = 13;
    private static final float FONT_SIZE = 10f;
    private static final int LINES_PER_PAGE = 14;
    private static final int WRAP_UNITS = 28;
    private static final String MARKER = "MARQUEURPOSITION";
    private static final int MARKER_LINE = 3;

    // Reflowable leg text size in pixels. Reflow widths derive from measured
    // advances so the line-span assertions hold for any device font metrics.
    private static final float TEXT_SIZE = 20f;

    public static void run(File dir) throws Exception {
        checkDir(dir);

        List<String> book = makeBook();
        byte[] bookBytes = String.join("\n", book).getBytes(StandardCharsets.UTF_8);

        // --- Reflowable leg: UTF-8 passage anchored across two StaticLayout reflows ---
        File primary = new File(dir, "book.txt");
        File backup = new File(dir, "copy.txt");
        write(primary, bookBytes);
        if (!Arrays.equals(read(primary), bookBytes)) {
            throw new Exception("BookCheck: reopen changed the book bytes");
        }
        String original = book.get(0);
        int start = original.indexOf(ANCHOR_MARKER);
        Check.checkpoint(dir, 3, original.substring(0, start).getBytes(StandardCharsets.UTF_8).length);
        copy(primary, backup);
        if (!primary.delete() || primary.exists()) {
            throw new Exception("BookCheck: cannot delete the original book.txt");
        }
        try {
            read(primary);
            throw new Exception("BookCheck: lost source still readable");
        } catch (IOException expected) {
            // The lost path must fail to open.
        }

        // Every assertion below reads the offline copy, never the original.
        byte[] copied = read(backup);
        if (!Arrays.equals(copied, bookBytes)) {
            throw new Exception("BookCheck: copy changed the book bytes");
        }
        String copiedText;
        try {
            copiedText = decodePrefix(copied, copied.length);
        } catch (Exception error) {
            throw new Exception("BookCheck: copy is not valid UTF-8", error);
        }
        List<String> sections = Arrays.asList(copiedText.split("\n"));
        if (!sections.equals(book)) {
            throw new Exception("BookCheck: copy changed the book sections");
        }

        String section = sections.get(0);
        int markerAt = section.indexOf(ANCHOR_MARKER);
        if (markerAt < 0) {
            throw new Exception("BookCheck: anchor missing from the copy");
        }
        int anchorStart = markerAt;
        int anchorEnd = section.length();
        String anchorText = section.substring(anchorStart);
        Set<Integer> widths = utf8Widths(anchorText);
        if (!widths.contains(2) || !widths.contains(3) || !widths.contains(4)) {
            throw new Exception("BookCheck: anchor lacks multibyte UTF-8 sequences: " + widths);
        }
        byte[] sectionData = section.getBytes(StandardCharsets.UTF_8);
        int byteStart = sectionData.length - anchorText.getBytes(StandardCharsets.UTF_8).length;
        int byteEnd = sectionData.length;

        TextPaint paint = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        paint.setTextSize(TEXT_SIZE);
        float sectionWidth = paint.measureText(section);
        float anchorWidth = paint.measureText(anchorText);
        // Narrow enough that the section wraps and the anchor spans several
        // lines; wide enough that the whole section fits on a single line.
        int narrowWidth = Math.max(1, Math.min(
                Math.round(sectionWidth / 6f), Math.round(anchorWidth / 2f)));
        int wideWidth = Math.round(sectionWidth * 2f) + 1;
        StaticLayout narrow = reflow(section, paint, narrowWidth);
        StaticLayout wide = reflow(section, paint, wideWidth);
        checkTiling(narrow, section.length(), "width " + narrowWidth);
        checkTiling(wide, section.length(), "width " + wideWidth);
        if (narrow.getLineCount() <= wide.getLineCount()) {
            throw new Exception("BookCheck: both reflows broke identically at "
                    + narrow.getLineCount() + " lines");
        }
        Passage narrowPassage = extract(section, narrow, anchorStart, anchorEnd);
        Passage widePassage = extract(section, wide, anchorStart, anchorEnd);
        if (!narrowPassage.text.equals(anchorText) || !widePassage.text.equals(anchorText)) {
            throw new Exception("BookCheck: anchored passage changed across reflows");
        }
        if (narrowPassage.lines < 2 || widePassage.lines != 1) {
            throw new Exception("BookCheck: anchor spans " + narrowPassage.lines + " and "
                    + widePassage.lines + " lines, expected a reflow difference");
        }

        // Resume from the persisted UTF-8 byte offset alone, at both reflows.
        int[] range = utf16Range(sectionData, Check.resume(dir, 3), byteEnd);
        if (range[0] != anchorStart || range[0] + range[1] != anchorEnd) {
            throw new Exception("BookCheck: byte offset does not map back to the anchor");
        }
        if (!extract(section, narrow, range[0], range[0] + range[1]).text.equals(anchorText)
                || !extract(section, wide, range[0], range[0] + range[1]).text.equals(anchorText)) {
            throw new Exception("BookCheck: resume changed the anchored passage");
        }

        // Invalid byte positions must be rejected, not silently clamped.
        int emojiAt = section.indexOf(EMOJI);
        if (emojiAt < 0) {
            throw new Exception("BookCheck: emoji missing from the anchor");
        }
        int emojiByte = section.substring(0, emojiAt).getBytes(StandardCharsets.UTF_8).length;
        expectInvalidOffset(sectionData, emojiByte + 1, byteEnd, "mid-sequence start");
        expectInvalidOffset(sectionData, 0, emojiByte + 1, "mid-sequence end");
        expectInvalidOffset(sectionData, -1, byteEnd, "negative start");
        expectInvalidOffset(sectionData, 0, sectionData.length + 1, "end beyond the data");
        expectInvalidOffset(sectionData, byteEnd, byteStart, "reversed range");

        // --- Fixed-layout leg: generated PDF read back through PdfRenderer ---
        List<String> lines = new ArrayList<>();
        for (String bookSection : book) {
            lines.addAll(fixedWrap(bookSection, WRAP_UNITS));
        }
        lines.add(MARKER_LINE, MARKER);
        List<List<String>> expectedPages = new ArrayList<>();
        for (int from = 0; from < lines.size(); from += LINES_PER_PAGE) {
            expectedPages.add(new ArrayList<>(
                    lines.subList(from, Math.min(from + LINES_PER_PAGE, lines.size()))));
        }
        if (expectedPages.size() < 2) {
            throw new Exception("BookCheck: generated " + expectedPages.size()
                    + " page(s), need at least 2 for page index 1");
        }
        File pdfPrimary = new File(dir, "book.pdf");
        File pdfBackup = new File(dir, "copy.pdf");
        writePdf(pdfPrimary, expectedPages);
        Bitmap baseline = renderPage(pdfPrimary, 1);
        Check.checkpoint(dir, 4, 1);
        copy(pdfPrimary, pdfBackup);
        if (!pdfPrimary.delete() || pdfPrimary.exists()) {
            throw new Exception("BookCheck: cannot delete the original book.pdf");
        }
        boolean lostOpenable = true;
        try {
            ParcelFileDescriptor.open(pdfPrimary, ParcelFileDescriptor.MODE_READ_ONLY).close();
        } catch (IOException expected) {
            lostOpenable = false;
        }
        if (lostOpenable) {
            throw new Exception("BookCheck: lost PDF still opens");
        }
        verifyPdf(pdfBackup, expectedPages, baseline);

        System.out.println("PASS multilingual book, UTF-8 anchor across two StaticLayout "
                + "reflows, fixed-layout PDF via PdfDocument and PdfRenderer, reopen, "
                + "resume, loss and copy");
    }

    private static void checkDir(File dir) throws Exception {
        if (dir == null) {
            throw new Exception("BookCheck: null directory");
        }
        if (!dir.exists()) {
            throw new Exception("BookCheck: directory does not exist: " + dir);
        }
        if (!dir.isDirectory()) {
            throw new Exception("BookCheck: not a directory: " + dir);
        }
        String[] entries = dir.list();
        if (entries == null) {
            throw new Exception("BookCheck: cannot list directory: " + dir);
        }
        if (entries.length != 0) {
            throw new Exception("BookCheck: directory not empty: " + dir);
        }
        if (!dir.canWrite()) {
            throw new Exception("BookCheck: directory not writable: " + dir);
        }
    }

    private static List<String> makeBook() {
        List<String> sections = new ArrayList<>();
        for (int s = 0; s < 4; s++) {
            StringBuilder words = new StringBuilder();
            for (int i = 0; i < 30; i++) {
                String[] bank = BANKS[(s + i) % BANKS.length];
                if (words.length() > 0) {
                    words.append(' ');
                }
                words.append(bank[(s * 3 + i * 7) % bank.length]);
            }
            sections.add(words.toString());
        }
        sections.set(0, sections.get(0) + " " + ANCHOR_SENTENCE);
        return sections;
    }

    // Greedy word wrap at a fixed UTF-16 budget, independent of font metrics,
    // so page indices stay stable like a fixed-layout edition.
    private static List<String> fixedWrap(String section, int maxUnits) {
        List<String> lines = new ArrayList<>();
        String current = "";
        for (String word : section.split(" ")) {
            if (!current.isEmpty() && current.length() + 1 + word.length() > maxUnits) {
                lines.add(current);
                current = word;
            } else {
                current = current.isEmpty() ? word : current + " " + word;
            }
        }
        if (!current.isEmpty()) {
            lines.add(current);
        }
        return lines;
    }

    private static StaticLayout reflow(String text, TextPaint paint, int width) {
        return StaticLayout.Builder.obtain(text, 0, text.length(), paint, width)
                .setAlignment(Layout.Alignment.ALIGN_NORMAL)
                .setLineSpacing(0f, 1f)
                .setIncludePad(false)
                .setBreakStrategy(Layout.BREAK_STRATEGY_SIMPLE)
                .setHyphenationFrequency(Layout.HYPHENATION_FREQUENCY_NONE)
                .build();
    }

    // Lines must tile the whole section: no gap, no overlap, full coverage.
    private static void checkTiling(StaticLayout layout, int length, String label)
            throws Exception {
        int count = layout.getLineCount();
        if (count == 0) {
            throw new Exception("BookCheck: reflow at " + label + " produced no lines");
        }
        if (layout.getLineStart(0) != 0) {
            throw new Exception("BookCheck: reflow at " + label + " starts at "
                    + layout.getLineStart(0));
        }
        for (int line = 1; line < count; line++) {
            if (layout.getLineStart(line) != layout.getLineEnd(line - 1)) {
                throw new Exception("BookCheck: reflow at " + label + " leaves a gap at "
                        + layout.getLineStart(line));
            }
        }
        if (layout.getLineEnd(count - 1) != length) {
            throw new Exception("BookCheck: reflow at " + label + " stops at "
                    + layout.getLineEnd(count - 1) + " of " + length);
        }
    }

    private static final class Passage {
        final String text;
        final int lines;

        Passage(String text, int lines) {
            this.text = text;
            this.lines = lines;
        }
    }

    // Concatenate the parts of the anchored range covered by each line, in order.
    private static Passage extract(String text, StaticLayout layout, int start, int end) {
        StringBuilder builder = new StringBuilder();
        int lines = 0;
        for (int line = 0; line < layout.getLineCount(); line++) {
            int from = Math.max(layout.getLineStart(line), start);
            int to = Math.min(layout.getLineEnd(line), end);
            if (to > from) {
                builder.append(text, from, to);
                lines++;
            }
        }
        return new Passage(builder.toString(), lines);
    }

    // Widths of the UTF-8 sequences in a string, to prove multibyte coverage.
    private static Set<Integer> utf8Widths(String text) {
        Set<Integer> widths = new HashSet<>();
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        int index = 0;
        while (index < bytes.length) {
            int lead = bytes[index] & 0xFF;
            int width = lead < 0x80 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : 4;
            widths.add(width);
            index += width;
        }
        return widths;
    }

    // Strict UTF-8 decoding of a byte prefix: a prefix ending inside a
    // multibyte sequence is rejected instead of being replaced.
    private static String decodePrefix(byte[] data, int end) throws Exception {
        try {
            return StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(data, 0, end))
                    .toString();
        } catch (CharacterCodingException error) {
            throw new Exception("BookCheck: byte offset " + end + " is not a UTF-8 boundary",
                    error);
        }
    }

    // Map a UTF-8 byte offset range back to UTF-16 units, rejecting
    // non-boundary offsets the way a content adapter must.
    private static int[] utf16Range(byte[] data, int byteStart, int byteEnd) throws Exception {
        if (byteStart < 0 || byteEnd > data.length || byteStart > byteEnd) {
            throw new Exception("BookCheck: byte range [" + byteStart + ", " + byteEnd
                    + ") out of bounds for " + data.length + " bytes");
        }
        int head = decodePrefix(data, byteStart).length();
        int full = decodePrefix(data, byteEnd).length();
        return new int[] {head, full - head};
    }

    private static void expectInvalidOffset(byte[] data, int start, int end, String label)
            throws Exception {
        boolean rejected = false;
        try {
            utf16Range(data, start, end);
        } catch (Exception expected) {
            rejected = expected.getMessage() != null
                    && expected.getMessage().startsWith("BookCheck:");
        }
        if (!rejected) {
            throw new Exception("BookCheck: accepted invalid byte range [" + start + ", " + end
                    + ") (" + label + ")");
        }
    }

    private static void writePdf(File file, List<List<String>> pages) throws Exception {
        PdfDocument document = new PdfDocument();
        try {
            int number = 1;
            for (List<String> pageLines : pages) {
                PdfDocument.PageInfo info = new PdfDocument.PageInfo.Builder(
                        PAGE_WIDTH, PAGE_HEIGHT, number).create();
                PdfDocument.Page page = document.startPage(info);
                try {
                    Canvas canvas = page.getCanvas();
                    Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
                    paint.setColor(Color.BLACK);
                    paint.setTextSize(FONT_SIZE);
                    float baseline = FIRST_BASELINE;
                    for (String line : pageLines) {
                        canvas.drawText(line, MARGIN_X, baseline, paint);
                        baseline += LEADING;
                    }
                } finally {
                    document.finishPage(page);
                }
                number++;
            }
            FileOutputStream out = new FileOutputStream(file);
            try {
                document.writeTo(out);
            } finally {
                out.close();
            }
        } finally {
            document.close();
        }
    }

    private static Bitmap renderPage(File file, int index) throws Exception {
        ParcelFileDescriptor descriptor =
                ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY);
        PdfRenderer renderer = null;
        try {
            renderer = new PdfRenderer(descriptor);
            return renderOpenPage(renderer, index);
        } finally {
            if (renderer != null) {
                renderer.close();
            } else {
                descriptor.close();
            }
        }
    }

    private static Bitmap renderOpenPage(PdfRenderer renderer, int index) throws Exception {
        PdfRenderer.Page page = renderer.openPage(index);
        try {
            if (Math.abs(page.getWidth() - PAGE_WIDTH) > 1
                    || Math.abs(page.getHeight() - PAGE_HEIGHT) > 1) {
                throw new Exception("BookCheck: page " + index + " bounds "
                        + page.getWidth() + "x" + page.getHeight() + ", expected "
                        + PAGE_WIDTH + "x" + PAGE_HEIGHT);
            }
            // A bitmap sized like the page in points renders one point per pixel.
            Bitmap bitmap = Bitmap.createBitmap(
                    page.getWidth(), page.getHeight(), Bitmap.Config.ARGB_8888);
            bitmap.eraseColor(Color.WHITE);
            page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY);
            return bitmap;
        } finally {
            page.close();
        }
    }

    // Reopen a PDF copy and assert structure, page index 1 content and the
    // rejection of invalid page indices.
    private static void verifyPdf(File file, List<List<String>> expectedPages, Bitmap baseline)
            throws Exception {
        ParcelFileDescriptor descriptor =
                ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY);
        PdfRenderer renderer = null;
        try {
            renderer = new PdfRenderer(descriptor);
            if (renderer.getPageCount() != expectedPages.size()) {
                throw new Exception("BookCheck: page count " + renderer.getPageCount()
                        + ", expected " + expectedPages.size());
            }
            expectInvalidPage(renderer, -1);
            expectInvalidPage(renderer, renderer.getPageCount());
            Bitmap pageOne = renderOpenPage(renderer, Check.resume(file.getParentFile(), 4));
            checkBands(pageOne, expectedPages.get(1), "page 1");
            if (baseline != null && !samePixels(baseline, pageOne)) {
                throw new Exception("BookCheck: page 1 from the copy differs from the "
                        + "original render");
            }
            Bitmap pageZero = renderOpenPage(renderer, 0);
            if (samePixels(pageZero, pageOne)) {
                throw new Exception("BookCheck: page 1 is indistinguishable from page 0");
            }
        } finally {
            if (renderer != null) {
                renderer.close();
            } else {
                descriptor.close();
            }
        }
    }

    private static void expectInvalidPage(PdfRenderer renderer, int index) throws Exception {
        boolean rejected = false;
        try {
            PdfRenderer.Page page = renderer.openPage(index);
            page.close();
        } catch (IllegalArgumentException expected) {
            rejected = true;
        }
        if (!rejected) {
            throw new Exception("BookCheck: page index " + index + " was not rejected");
        }
    }

    // Each expected line band must carry ink; the strips above the first line
    // and below the last line must stay blank.
    private static void checkBands(Bitmap bitmap, List<String> pageLines, String label)
            throws Exception {
        float scaleX = bitmap.getWidth() / (float) PAGE_WIDTH;
        float scaleY = bitmap.getHeight() / (float) PAGE_HEIGHT;
        int left = Math.max(0, Math.round((MARGIN_X - 4) * scaleX));
        int right = Math.min(bitmap.getWidth() - 1,
                Math.round((PAGE_WIDTH - MARGIN_X + 4) * scaleX));
        int topStrip = Math.round((FIRST_BASELINE - 2 * FONT_SIZE) * scaleY);
        if (bandHasInk(bitmap, left, right, 0, topStrip)) {
            throw new Exception("BookCheck: " + label + " has ink above the first line");
        }
        for (int line = 0; line < pageLines.size(); line++) {
            float baseline = FIRST_BASELINE + line * LEADING;
            int top = Math.max(0, Math.round((baseline - FONT_SIZE) * scaleY));
            int bottom = Math.min(bitmap.getHeight() - 1,
                    Math.round((baseline + FONT_SIZE * 0.3f) * scaleY));
            if (!bandHasInk(bitmap, left, right, top, bottom)) {
                throw new Exception("BookCheck: " + label + " line " + line + " has no ink");
            }
        }
        float lastBaseline = FIRST_BASELINE + (pageLines.size() - 1) * LEADING;
        int bottomStrip = Math.min(bitmap.getHeight() - 1,
                Math.round((lastBaseline + FONT_SIZE) * scaleY));
        if (bandHasInk(bitmap, left, right, bottomStrip, bitmap.getHeight() - 1)) {
            throw new Exception("BookCheck: " + label + " has ink below the last line");
        }
    }

    private static boolean bandHasInk(Bitmap bitmap, int left, int right, int top, int bottom) {
        for (int y = Math.max(0, top); y <= Math.min(bitmap.getHeight() - 1, bottom); y++) {
            for (int x = left; x <= right; x++) {
                int pixel = bitmap.getPixel(x, y);
                int luminance = (Color.red(pixel) * 299 + Color.green(pixel) * 587
                        + Color.blue(pixel) * 114) / 1000;
                if (luminance < 128) {
                    return true;
                }
            }
        }
        return false;
    }

    private static boolean samePixels(Bitmap first, Bitmap second) {
        if (first.getWidth() != second.getWidth() || first.getHeight() != second.getHeight()) {
            return false;
        }
        for (int y = 0; y < first.getHeight(); y++) {
            for (int x = 0; x < first.getWidth(); x++) {
                if (first.getPixel(x, y) != second.getPixel(x, y)) {
                    return false;
                }
            }
        }
        return true;
    }

    private static void write(File file, byte[] data) throws IOException {
        FileOutputStream out = new FileOutputStream(file);
        try {
            out.write(data);
        } finally {
            out.close();
        }
    }

    private static byte[] read(File file) throws IOException {
        FileInputStream in = new FileInputStream(file);
        try {
            ByteArrayOutputStream buffer = new ByteArrayOutputStream();
            byte[] chunk = new byte[8192];
            int read;
            while ((read = in.read(chunk)) != -1) {
                buffer.write(chunk, 0, read);
            }
            return buffer.toByteArray();
        } finally {
            in.close();
        }
    }

    private static void copy(File from, File to) throws IOException {
        write(to, read(from));
    }
}
