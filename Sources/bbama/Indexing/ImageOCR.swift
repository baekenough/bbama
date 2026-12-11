import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Vision

/// On-device text recognition (Apple Vision) so text inside images and scanned PDFs becomes searchable.
///
/// Opt-in: it is switched on by adding the image extensions below to `allowedExtensions`
/// (Settings → 인덱싱 → 이미지·스캔 문서 글자 검색). Nothing leaves the Mac.
enum ImageOCR {
    /// Image formats ImageIO can decode on macOS 14+.
    static let imageExtensions: [String] = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp"]

    /// Images whose longest side is below this are icons / thumbnails: skip them.
    static let minLongestSide = 200
    /// Images are downscaled to at most this many pixels on the longest side before recognition
    /// (keeps memory bounded for 40+ MP photos; text stays legible).
    static let maxRecognitionSide = 4096
    /// Scanned PDFs: recognize at most this many pages.
    static let maxPDFPages = 10
    /// A PDF whose extracted text is shorter than this is treated as a scan (image-only pages).
    static let scannedPDFTextThreshold = 30
    /// Pause between recognitions so a large backlog does not pin the CPU.
    static let throttle: Duration = .milliseconds(60)

    static let ocrHeading = "이미지 속 글자"

    static func isImagePath(_ path: String) -> Bool {
        imageExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    /// The feature is on when the image extensions are part of the scanned extensions.
    static func isEnabled(allowedExtensions: [String]) -> Bool {
        let set = Set(allowedExtensions.map { $0.lowercased() })
        return imageExtensions.contains { set.contains($0) }
    }

    static func setEnabled(_ on: Bool, allowedExtensions: inout [String]) {
        if on {
            for ext in imageExtensions where !allowedExtensions.contains(ext) {
                allowedExtensions.append(ext)
            }
        } else {
            let imgs = Set(imageExtensions)
            allowedExtensions.removeAll { imgs.contains($0.lowercased()) }
        }
    }

    /// Reads the saved settings (the KordocRunner has no settings handle).
    static func isEnabledInSavedSettings() -> Bool {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return false
        }
        let url = appSupport.appendingPathComponent("bbama/settings.json")
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(BbamaSettings.self, from: data)
        else { return false }
        return isEnabled(allowedExtensions: settings.allowedExtensions)
    }

    /// Cloud "online-only" placeholder: opening it would start a download, so never read it.
    static func isDataless(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_flags & 0x4000_0000) != 0 // SF_DATALESS
    }

    // MARK: - Recognition

    enum OCRSkip: Error, Equatable {
        case unreadable
        case tooSmall(width: Int, height: Int)
        case dataless
    }

    /// Pixel size from the image header only (no full decode).
    static func pixelSize(of url: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }

    /// Recognizes text in an image file. Throws `OCRSkip` for files that should not be recognized.
    static func recognizeImage(at path: String) throws -> String {
        if isDataless(path) { throw OCRSkip.dataless }
        let url = URL(fileURLWithPath: path)
        guard let (w, h) = pixelSize(of: url) else { throw OCRSkip.unreadable }
        if max(w, h) < minLongestSide || min(w, h) < 16 {
            throw OCRSkip.tooSmall(width: w, height: h)
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw OCRSkip.unreadable
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, // honour EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: min(max(w, h), maxRecognitionSide),
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw OCRSkip.unreadable
        }
        return try recognize(cgImage: cg)
    }

    /// Runs Vision on a CGImage and returns the text in reading order (top-to-bottom, left-to-right).
    static func recognize(cgImage: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        let lines: [(box: CGRect, text: String)] = (request.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let t = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : (obs.boundingBox, t)
        }
        return orderLines(lines)
    }

    /// Groups recognized fragments into visual rows (Vision boxes are normalized, origin bottom-left).
    static func orderLines(_ items: [(box: CGRect, text: String)]) -> String {
        let sorted = items.sorted { $0.box.midY > $1.box.midY }
        var rows: [[(box: CGRect, text: String)]] = []
        for item in sorted {
            if let last = rows.last?.last,
               abs(last.box.midY - item.box.midY) < max(0.004, min(last.box.height, item.box.height) * 0.5) {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return rows
            .map { $0.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ") }
            .joined(separator: "\n")
    }

    /// Renders up to `maxPDFPages` pages of a PDF and recognizes each. Returns one string per page
    /// (empty string for pages without recognizable text).
    static func recognizePDF(at path: String, maxPages: Int = maxPDFPages) throws -> [String] {
        if isDataless(path) { throw OCRSkip.dataless }
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)), !doc.isLocked else {
            throw OCRSkip.unreadable
        }
        var pages: [String] = []
        for i in 0..<min(doc.pageCount, maxPages) {
            guard let page = doc.page(at: i) else { pages.append(""); continue }
            guard let cg = render(page: page) else { pages.append(""); continue }
            pages.append((try? recognize(cgImage: cg)) ?? "")
        }
        return pages
    }

    /// ~200 dpi, longest side capped at 2,800 px.
    static func render(page: PDFPage) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(200.0 / 72.0, 2800.0 / max(bounds.width, bounds.height))
        let w = Int((bounds.width * scale).rounded()), h = Int((bounds.height * scale).rounded())
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    // MARK: - Results in the kordoc result shape (so the existing ingest path stores them)

    static func truncate(_ s: String, _ maxChars: Int) -> String {
        s.count <= maxChars ? s : String(s.prefix(maxChars))
    }

    static func imageResult(path: String, maxChars: Int) -> KordocWorkerResult {
        do {
            return textResult(path: path, text: try recognizeImage(at: path), maxChars: maxChars)
        } catch OCRSkip.tooSmall(let w, let h) {
            return failure(path, "이미지가 작아 글자 인식을 건너뜀 (\(w)×\(h)px)")
        } catch OCRSkip.dataless {
            return failure(path, "온라인 전용 파일이라 읽지 않음")
        } catch OCRSkip.unreadable {
            return failure(path, "이미지를 열 수 없습니다")
        } catch {
            return failure(path, "글자 인식 실패: \(error.localizedDescription)")
        }
    }

    /// An image's recognized text as a parsed document (no text = indexed by file name only).
    static func textResult(path: String, text: String, maxChars: Int) -> KordocWorkerResult {
        let t = truncate(text, maxChars)
        return KordocWorkerResult(
            path: path, success: true, title: nil, toc: [], has_tables: false,
            preview: t,
            sections: t.isEmpty ? [] : [SectionInputDTO(heading_path: ocrHeading, content: t, has_table: false)],
            error: nil
        )
    }

    static func failure(_ path: String, _ message: String) -> KordocWorkerResult {
        KordocWorkerResult(path: path, success: false, title: nil, toc: nil, has_tables: nil,
                           preview: nil, sections: nil, error: message)
    }

    /// Visible text length, ignoring the `![image](image_001.png)` placeholders kordoc emits for
    /// embedded page images (a scan is nothing but those).
    static func extractedTextLength(_ r: KordocWorkerResult) -> Int {
        func visible(_ s: String) -> Int {
            s.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: "", options: .regularExpression)
                .filter { !$0.isWhitespace }.count
        }
        let body = (r.sections ?? []).reduce(0) { $0 + visible($1.content) }
        return max(body, visible(r.preview ?? ""))
    }

    static func isScannedPDFCandidate(_ r: KordocWorkerResult) -> Bool {
        r.success
            && URL(fileURLWithPath: r.path).pathExtension.lowercased() == "pdf"
            && extractedTextLength(r) < scannedPDFTextThreshold
    }

    /// Replaces a scanned PDF's (near-)empty kordoc result with recognized page text.
    /// Returns the original result when nothing was recognized.
    static func supplementScannedPDF(_ r: KordocWorkerResult, maxChars: Int) -> KordocWorkerResult {
        guard let pages = try? recognizePDF(at: r.path) else { return r }
        return pdfResult(from: r, pages: pages, maxChars: maxChars)
    }

    /// Merges recognized page texts into a kordoc PDF result (unchanged when no page had text).
    static func pdfResult(from r: KordocWorkerResult, pages: [String], maxChars: Int) -> KordocWorkerResult {
        var sections: [SectionInputDTO] = []
        var budget = maxChars
        for (i, text) in pages.enumerated() where !text.isEmpty && budget > 0 {
            let t = truncate(text, budget)
            budget -= t.count
            sections.append(SectionInputDTO(heading_path: "\(ocrHeading) · \(i + 1)쪽", content: t, has_table: false))
        }
        guard !sections.isEmpty else { return r }
        let preview = sections.map(\.content).joined(separator: "\n")
        return KordocWorkerResult(
            path: r.path, success: true, title: r.title, toc: r.toc ?? [], has_tables: r.has_tables ?? false,
            preview: truncate(preview, 2000), sections: sections, error: nil
        )
    }
}

/// Routes image files away from the kordoc worker to Vision, and adds OCR to scanned PDFs.
/// Hooked at the top of `KordocRunner.parseBatch`, so both full scans and FSEvents changes use it
/// and every result goes through the existing upsert / mark-failed path (resumable per chunk).
enum ImageOCRRouter {
    /// Set while the router itself calls back into `parseBatch` for the non-image files.
    static let bypass = TaskLocal<Bool>(wrappedValue: false)

    /// Returns nil when OCR has nothing to do for this batch (kordoc then runs as before).
    static func route(files: [String], maxChars: Int, runner: KordocRunner) async throws -> [KordocWorkerResult]? {
        if bypass.get() { return nil }
        let images = files.filter(ImageOCR.isImagePath)
        let hasPDF = files.contains { URL(fileURLWithPath: $0).pathExtension.lowercased() == "pdf" }
        guard !images.isEmpty || (hasPDF && ImageOCR.isEnabledInSavedSettings()) else { return nil }

        let docs = files.filter { !ImageOCR.isImagePath($0) }
        var results: [KordocWorkerResult] = []
        if !docs.isEmpty {
            do {
                results = try await bypass.withValue(true) {
                    try await runner.parseBatch(files: docs, maxChars: maxChars)
                }
            } catch {
                // Same outcome the caller would record for the documents; images still get recognized.
                if images.isEmpty { throw error }
                results = docs.map { ImageOCR.failure($0, error.localizedDescription) }
            }
        }

        for (i, r) in results.enumerated() where ImageOCR.isScannedPDFCandidate(r) {
            results[i] = await runLowPriority { ImageOCR.supplementScannedPDF(r, maxChars: maxChars) }
            try? await Task.sleep(for: ImageOCR.throttle)
        }
        for path in images {
            if Task.isCancelled { break }
            results.append(await runLowPriority { ImageOCR.imageResult(path: path, maxChars: maxChars) })
            try? await Task.sleep(for: ImageOCR.throttle)
        }
        return results
    }

    private static func runLowPriority<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .background) { work() }.value
    }
}
