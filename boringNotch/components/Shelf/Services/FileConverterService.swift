//
//  FileConverterService.swift
//  boringNotch
//
//  "Convert to" for shelf items. Everything runs with what macOS ships:
//  ImageIO / PDFKit for pictures and PDFs, AVFoundation for video and audio.
//  Results land in the app's temporary folder and appear in the shelf as new
//  (temporary) items, ready to drag to Finder, share or AirDrop.
//
//  Local only: no network, no extra tools, no logging.
//

import AppKit
import AVFoundation
import Foundation
import PDFKit
import UniformTypeIdentifiers

@MainActor
enum FileConverterService {

    enum Target: String, CaseIterable {
        case jpg, png, heic, tiff, pdf
        case pdfToPNG, pdfToJPG
        case mp4, m4a

        var title: String {
            switch self {
            case .jpg: return "JPEG (.jpg)"
            case .png: return "PNG (.png)"
            case .heic: return "HEIC (.heic)"
            case .tiff: return "TIFF (.tiff)"
            case .pdf: return "PDF (.pdf)"
            case .pdfToPNG: return "PNG, one image per page"
            case .pdfToJPG: return "JPEG, one image per page"
            case .mp4: return "MP4 video (.mp4)"
            case .m4a: return "Audio only (.m4a)"
            }
        }
    }

    enum ConversionError: LocalizedError {
        case unsupported
        case cannotRead
        case exportFailed(String)
        case noOutput

        var errorDescription: String? {
            switch self {
            case .unsupported: return "This file type cannot be converted to that format."
            case .cannotRead: return "The file could not be read."
            case .exportFailed(let reason): return "Conversion failed: \(reason)"
            case .noOutput: return "Conversion produced no file."
            }
        }
    }

    // MARK: Which targets make sense for a file

    static func targets(for url: URL) -> [Target] {
        guard let type = contentType(of: url) else { return [] }
        if type.conforms(to: .pdf) {
            return [.pdfToPNG, .pdfToJPG]
        }
        if type.conforms(to: .image) {
            var list: [Target] = [.jpg, .png, .heic, .tiff, .pdf]
            // Hide the format the file already has.
            if type.conforms(to: .jpeg) { list.removeAll { $0 == .jpg } }
            if type.conforms(to: .png) { list.removeAll { $0 == .png } }
            if type.conforms(to: .heic) { list.removeAll { $0 == .heic } }
            if type.conforms(to: .tiff) { list.removeAll { $0 == .tiff } }
            return list
        }
        if type.conforms(to: .movie) || type.conforms(to: .video) {
            return [.mp4, .m4a]
        }
        if type.conforms(to: .audio) {
            return [.m4a]
        }
        return []
    }

    private static func contentType(of url: URL) -> UTType? {
        url.accessSecurityScopedResource { scoped in
            (try? scoped.resourceValues(forKeys: [.contentTypeKey]).contentType)
                ?? UTType(filenameExtension: scoped.pathExtension)
        }
    }

    // MARK: Entry point used by the shelf menu

    /// Converts the shelf item and adds the result(s) to the shelf.
    static func convert(_ item: ShelfItem, to target: Target) {
        guard let sourceURL = item.fileURL else { return }
        let shelf = ShelfStateViewModel.shared
        shelf.isLoading = true
        Task { @MainActor in
            defer { shelf.isLoading = false }
            do {
                let outputs = try await sourceURL.accessSecurityScopedResource { scoped in
                    try await convertFile(at: scoped, to: target)
                }
                guard !outputs.isEmpty else { throw ConversionError.noOutput }
                let newItems: [ShelfItem] = outputs.compactMap { url in
                    guard let bookmark = try? Bookmark(url: url) else { return nil }
                    return ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: true)
                }
                shelf.add(newItems)
            } catch {
                showError(error)
            }
        }
    }

    // MARK: Conversions

    static func convertFile(at url: URL, to target: Target) async throws -> [URL] {
        switch target {
        case .jpg, .png, .heic, .tiff:
            return try await convertImage(at: url, to: target)
        case .pdf:
            guard let pdf = try await ImageProcessingService.shared.createPDF(
                from: [url], outputName: url.deletingPathExtension().lastPathComponent + ".pdf")
            else { throw ConversionError.noOutput }
            return [pdf]
        case .pdfToPNG, .pdfToJPG:
            return try await pdfPages(at: url, asJPEG: target == .pdfToJPG)
        case .mp4:
            return [try await exportMedia(at: url, preset: AVAssetExportPresetHighestQuality, fileType: .mp4, ext: "mp4")]
        case .m4a:
            return [try await exportMedia(at: url, preset: AVAssetExportPresetAppleM4A, fileType: .m4a, ext: "m4a")]
        }
    }

    private static func convertImage(at url: URL, to target: Target) async throws -> [URL] {
        let format: ImageConversionOptions.ImageFormat
        switch target {
        case .jpg: format = .jpeg
        case .png: format = .png
        case .heic: format = .heic
        default: format = .tiff
        }
        let options = ImageConversionOptions(format: format, compressionQuality: 0.9, maxDimension: nil, removeMetadata: false)
        guard let out = try await ImageProcessingService.shared.convertImage(from: url, options: options) else {
            throw ConversionError.noOutput
        }
        return [out]
    }

    private static func pdfPages(at url: URL, asJPEG: Bool) async throws -> [URL] {
        guard let document = PDFDocument(url: url) else { throw ConversionError.cannotRead }
        let pageCount = min(document.pageCount, 100)
        guard pageCount > 0 else { throw ConversionError.cannotRead }
        let baseName = url.deletingPathExtension().lastPathComponent
        var outputs: [URL] = []

        for index in 0..<pageCount {
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            // Render at 2x for crisp output.
            let size = NSSize(width: bounds.width * 2, height: bounds.height * 2)
            let image = page.thumbnail(of: size, for: .mediaBox)
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let data = rep.representation(
                    using: asJPEG ? .jpeg : .png,
                    properties: asJPEG ? [.compressionFactor: 0.9] : [:])
            else { continue }
            let name = String(format: "%@-page%02d.%@", baseName, index + 1, asJPEG ? "jpg" : "png")
            if let out = await TemporaryFileStorageService.shared.createTempFile(for: .data(data, suggestedName: name)) {
                outputs.append(out)
            }
        }
        return outputs
    }

    private static func exportMedia(at url: URL, preset: String, fileType: AVFileType, ext: String) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ConversionError.unsupported
        }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "." + ext)
        do {
            try await session.export(to: output, as: fileType)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw ConversionError.exportFailed(error.localizedDescription)
        }
        return output
    }

    // MARK: Error display

    private static func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could not convert file"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
