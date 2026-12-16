import AppKit
import CoreGraphics
import ImageIO

/// Complete local content shared by preview, copy and paste. Resolving never mutates the pasteboard.
enum ClipContent {
    case text(String)
    case image(Data, mimeType: String)

    enum Failure: Error, LocalizedError {
        case unavailable, writeFailed
        var errorDescription: String? {
            switch self {
            case .unavailable: "本地图片不完整或格式不支持，请先恢复原始图片。"
            case .writeFailed: "写入系统剪贴板失败，请重试。"
            }
        }
    }

    static func resolve(_ item: ClipItem, store: HistoryStore) throws -> Self {
        if item.kind == .text { return .text(item.content) }
        guard let id = item.blobID, let mime = item.mimeType,
              let bytes = try store.blob(id: id), !bytes.isEmpty,
              bytes.count == item.byteSize, ClipItem.contentHash(of: bytes) == item.contentHash,
              isImage(bytes, mime: mime) else { throw Failure.unavailable }
        return .image(bytes, mimeType: mime)
    }

    @MainActor
    func write(to pasteboard: NSPasteboard = .general) throws {
        let item = NSPasteboardItem()
        let populated: Bool
        switch self {
        case .text(let text): populated = item.setString(text, forType: .string)
        case .image(let bytes, let mime):
            guard !bytes.isEmpty, let type = PasteInjector.pasteboardType(forMime: mime) else { throw Failure.unavailable }
            populated = item.setData(bytes, forType: type)
        }
        guard populated, item.setString("1", forType: PrivacyFilter.internalUTI) else { throw Failure.writeFailed }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw Failure.writeFailed }
    }

    static func isImage(_ data: Data, mime: String) -> Bool {
        if mime == "application/pdf" {
            guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider) else { return false }
            return pdf.numberOfPages > 0
        }
        guard mime == "image/png" || mime == "image/tiff",
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source) as String?,
              type == (mime == "image/png" ? "public.png" : "public.tiff") else { return false }
        return CGImageSourceGetStatus(source) == .statusComplete
    }
}
