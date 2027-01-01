import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum AttachmentFormatting {
    static func byteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, bytes)), countStyle: .file)
    }

    static func symbolName(filename: String, mimeType: String?) -> String {
        let lowerMime = mimeType?.lowercased() ?? ""
        if lowerMime.hasPrefix("image/") { return "photo" }
        if lowerMime.contains("pdf") { return "doc.richtext" }
        if lowerMime.hasPrefix("audio/") { return "waveform" }
        if lowerMime.hasPrefix("video/") { return "film" }
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "md", "txt", "json", "swift", "rs", "py", "ts", "js": return "doc.text"
        case "zip", "tar", "gz": return "doc.zipper"
        default: return "doc"
        }
    }
}

struct MessageAttachmentsView: View {
    let attachments: [BridgeMessageAttachment]
    let isUserBubble: Bool
    let onPreviewImage: (String, Data) -> Void

    var body: some View {
        let images = attachments.filter(\.isImage)
        let files = attachments.filter { !$0.isImage }

        VStack(alignment: isUserBubble ? .trailing : .leading, spacing: 6) {
            if !images.isEmpty {
                HStack(spacing: 8) {
                    ForEach(images) { item in
                        imageCard(item)
                    }
                }
            }

            ForEach(files) { item in
                HStack(spacing: 8) {
                    Image(systemName: AttachmentFormatting.symbolName(filename: item.filename, mimeType: item.mimeType))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: item.filename)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let size = item.sizeBytes {
                            Text(verbatim: AttachmentFormatting.byteCount(size))
                                .font(.caption2)
                                .foregroundStyle(.secondaryText)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
                )
            }
        }
    }

    @ViewBuilder
    private func imageCard(_ item: BridgeMessageAttachment) -> some View {
        #if canImport(UIKit)
        if let data = item.thumbnailData, let uiImage = UIImage(data: data) {
            Button {
                onPreviewImage(item.filename, data)
            } label: {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 140, height: 140)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: item.filename))
        } else {
            fallbackImageChip(item)
        }
        #else
        fallbackImageChip(item)
        #endif
    }

    private func fallbackImageChip(_ item: BridgeMessageAttachment) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .foregroundStyle(.tint)
            Text(verbatim: item.filename)
                .font(.footnote)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ImageAttachmentPreviewSheet: View {
    let filename: String
    let data: Data

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                #if canImport(UIKit)
                if let uiImage = UIImage(data: data) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .padding()
                }
                #endif
            }
            .navigationTitle(Text(verbatim: filename))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("chatPreviewClose") { dismiss() }.tint(.primary)
                }
                ToolbarItem(placement: .primaryAction) {
                    #if canImport(UIKit)
                    if let uiImage = UIImage(data: data) {
                        ShareLink(
                            item: Image(uiImage: uiImage),
                            preview: SharePreview(filename, image: Image(uiImage: uiImage))
                        ) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .tint(.primary)
                    }
                    #endif
                }
            }
        }
    }
}
