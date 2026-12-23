import AppCore
import AppKit
import CoreText
import Foundation
import PDFKit
import Testing

@testable import AppUI

/// Swift Testing has an `Attachment` of its own. In this target the name means the app's.
typealias Attachment = AppCore.Attachment

/// A scratch folder of files to attach, removed when released. Its name carries a marker,
/// so a test can check that where a file was is written nowhere.
final class ScratchFiles: Sendable {
    let folder: URL

    init(marker: String = "SCRATCH") throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "\(marker)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The folder's path, for searching files and preferences for it.
    var path: String { folder.path(percentEncoded: false) }

    func url(_ name: String) -> URL {
        folder.appending(path: name, directoryHint: .notDirectory)
    }

    @discardableResult
    func write(_ name: String, _ text: String) throws -> URL {
        try write(name, data: Data(text.utf8))
    }

    @discardableResult
    func write(_ name: String, data: Data) throws -> URL {
        let url = url(name)
        try data.write(to: url)
        return url
    }

    /// A PDF with one page for each string, its lines drawn as text. An empty string makes
    /// a page with a drawing and no text, which is what a scan is.
    @discardableResult
    func writePDF(_ name: String, pages: [String]) throws -> URL {
        try write(name, data: Self.pdf(pages: pages))
    }

    static func pdf(pages: [String]) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: CGDataConsumer(data: data as CFMutableData)!, mediaBox: &box, nil)!
        let font = NSFont(name: "Helvetica", size: 14)!
        for page in pages {
            context.beginPDFPage(nil)
            if page.isEmpty {
                context.fill(CGRect(x: 100, y: 100, width: 200, height: 300))
            }
            for (index, text) in page.split(separator: "\n").enumerated() {
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: String(text), attributes: [.font: font])
                )
                context.textPosition = CGPoint(x: 72, y: 700 - CGFloat(index) * 20)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    /// A small PDF of very many pages: its page tree lists `pages` page objects that share
    /// one content stream of `lines` lines of text. 10,000 pages of ten lines are 1.4 MB
    /// of file and 7.5 MB of text.
    static func manyPagePDF(pages: Int, lines: Int = 10) -> Data {
        var content = "BT /F1 10 Tf 40 780 Td 11 TL\n"
        for line in 0..<lines {
            content += "(Line \(line) of filler text that pads this page out to a kilobyte or so of words) Tj T*\n"
        }
        content += "ET\n"
        let kids = (0..<pages).map { "\($0 + 6) 0 R" }.joined(separator: " ")
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [\(kids)] /Count \(pages) >>",
            "<< /Font << /F1 5 0 R >> >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources 3 0 R >>"
        objects += Array(repeating: page, count: pages)
        var data = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = []
        for (index, body) in objects.enumerated() {
            offsets.append(data.count)
            data.append(Data("\(index + 1) 0 obj\n\(body)\nendobj\n".utf8))
        }
        let start = data.count
        var table = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets {
            table += String(repeating: "0", count: 10 - String(offset).count) + "\(offset) 00000 n \n"
        }
        table += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n"
        data.append(Data(table.utf8))
        return data
    }

    /// The same PDF, needing a password to open.
    static func lockedPDF(pages: [String]) throws -> Data {
        let document = try #require(PDFDocument(data: pdf(pages: pages)))
        return try #require(
            document.dataRepresentation(options: [
                PDFDocumentWriteOption.userPasswordOption: "open-sesame",
                PDFDocumentWriteOption.ownerPasswordOption: "owner",
            ])
        )
    }
}

extension AttachmentTray {
    /// Waits until every file offered so far has been read.
    func settle() async {
        while let task = readTask, isReading {
            await task.value
        }
    }
}
