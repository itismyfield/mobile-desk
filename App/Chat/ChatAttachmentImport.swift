import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

private struct StagedPhotoFile: Transferable {
    let fileURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("MobileDeskAttachments", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = received.file.pathExtension
            let name = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
            let destination = dir.appendingPathComponent(name)
            try FileManager.default.copyItem(at: received.file, to: destination)
            return Self(fileURL: destination)
        }
    }
}

enum ChatAttachmentImport {
    static func photo(_ item: PhotosPickerItem) async -> BridgeAttachmentPayload? {
        guard let staged = try? await item.loadTransferable(type: StagedPhotoFile.self) else { return nil }
        let contentType = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg
        let ext = staged.fileURL.pathExtension.isEmpty
            ? (contentType.preferredFilenameExtension ?? "jpg")
            : staged.fileURL.pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType
            ?? contentType.preferredMIMEType
            ?? "image/jpeg"
        return await payload(
            stagedURL: staged.fileURL,
            filename: "photo-\(UUID().uuidString.prefix(8)).\(ext)",
            mimeType: mime,
            isImage: true
        )
    }

    static func file(_ url: URL) async -> BridgeAttachmentPayload? {
        let ext = url.pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let stagedURL = await Task.detached(priority: .userInitiated) { () -> URL? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            guard let directory = try? stagedAttachmentsDirectory() else { return nil }
            let name = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
            let destination = directory.appendingPathComponent(name)
            do {
                try FileManager.default.copyItem(at: url, to: destination)
                return destination
            } catch {
                Conversation.removeStagedFileIfNeeded(destination)
                return nil
            }
        }.value
        guard let stagedURL else { return nil }
        return await payload(
            stagedURL: stagedURL,
            filename: url.lastPathComponent,
            mimeType: mime,
            isImage: mime.lowercased().hasPrefix("image/")
        )
    }

    private static func payload(
        stagedURL: URL,
        filename: String,
        mimeType: String,
        isImage: Bool
    ) async -> BridgeAttachmentPayload? {
        await Task.detached(priority: .userInitiated) {
            do {
                return try BridgeAttachmentPayload(
                    filename: filename,
                    mimeType: mimeType,
                    fileURL: stagedURL,
                    thumbnailData: makeThumbnailData(for: stagedURL, isImage: isImage)
                )
            } catch {
                Conversation.removeStagedFileIfNeeded(stagedURL)
                return nil
            }
        }.value
    }

    private static func makeThumbnailData(for fileURL: URL, isImage: Bool) -> Data? {
        #if canImport(UIKit)
        guard isImage,
              let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.72)
        #else
        return nil
        #endif
    }

    private static func stagedAttachmentsDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileDeskAttachments", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
