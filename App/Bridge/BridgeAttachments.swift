import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

struct BridgeAttachmentPayload: Sendable, Equatable, Identifiable {
    static let maxFilenameUTF8Bytes = 120
    private static let maxPreservedExtensionUTF8Bytes = 24
    private static let hashChunkSize = 64 * 1024

    let id: String
    let filename: String
    let mimeType: String
    let fileURL: URL?
    let inlineData: Data?
    let thumbnailData: Data?
    let sizeBytes: Int
    let sha256Hex: String

    init(
        id: String = UUID().uuidString,
        filename: String,
        mimeType: String,
        fileURL: URL,
        thumbnailData: Data? = nil
    ) throws {
        let safeName = try Self.sanitizedFilename(filename)
        let cleanMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMime.isEmpty, cleanMime.contains("/"), !cleanMime.contains("\0") else {
            throw BridgeError.invalidInput
        }
        let (size, digestHex) = try Self.streamHashAndSize(of: fileURL)
        guard size > 0 else {
            throw BridgeError.invalidInput
        }
        self.id = id
        self.filename = safeName
        self.mimeType = cleanMime
        self.fileURL = fileURL
        self.inlineData = nil
        self.thumbnailData = thumbnailData
        self.sizeBytes = size
        self.sha256Hex = digestHex
    }

    init(id: String = UUID().uuidString, filename: String, mimeType: String, data: Data) throws {
        let safeName = try Self.sanitizedFilename(filename)
        let cleanMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMime.isEmpty, cleanMime.contains("/"), !cleanMime.contains("\0"), !data.isEmpty else {
            throw BridgeError.invalidInput
        }
        self.id = id
        self.filename = safeName
        self.mimeType = cleanMime
        self.fileURL = nil
        self.inlineData = data
        self.thumbnailData = cleanMime.lowercased().hasPrefix("image/") && data.count <= 256 * 1024 ? data : nil
        self.sizeBytes = data.count
        self.sha256Hex = Self.sha256Hex(of: data)
    }

    private static func streamHashAndSize(of fileURL: URL) throws -> (Int, String) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var total = 0
        #if canImport(CryptoKit)
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: hashChunkSize) ?? Data()
            if chunk.isEmpty { break }
            total += chunk.count
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (total, hex)
        #else
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: hashChunkSize) ?? Data()
            if chunk.isEmpty { break }
            total += chunk.count
        }
        return (total, "\(total)")
        #endif
    }

    private static func sha256Hex(of data: Data) -> String {
        #if canImport(CryptoKit)
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        "\(data.count)"
        #endif
    }

    static func percentEncodedHeaderFilename(_ filename: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? filename
    }

    private static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var out = ""
        var used = 0
        for ch in value {
            let len = ch.utf8.count
            if used + len > maxBytes {
                break
            }
            out.append(ch)
            used += len
        }
        return out
    }

    static func sanitizedFilename(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BridgeError.invalidInput
        }
        guard trimmed.utf8.count > maxFilenameUTF8Bytes else {
            return trimmed
        }
        if let dotIndex = trimmed.lastIndex(of: "."), dotIndex > trimmed.startIndex {
            let stem = String(trimmed[..<dotIndex])
            let extWithDot = String(trimmed[dotIndex...])
            let extBody = trimmed[trimmed.index(after: dotIndex)...]
            if !stem.isEmpty, !extBody.isEmpty, extWithDot.utf8.count <= maxPreservedExtensionUTF8Bytes {
                let maxStemBytes = maxFilenameUTF8Bytes - extWithDot.utf8.count
                let cut = truncateUTF8(stem, maxBytes: maxStemBytes)
                let cleaned = cut.trimmingCharacters(in: CharacterSet(charactersIn: "._"))
                let finalStem = cleaned.isEmpty ? cut : cleaned
                guard !finalStem.isEmpty else { throw BridgeError.invalidInput }
                return finalStem + extWithDot
            }
        }
        let fallback = truncateUTF8(trimmed, maxBytes: maxFilenameUTF8Bytes)
        guard !fallback.isEmpty, fallback != ".", fallback != ".." else {
            throw BridgeError.invalidInput
        }
        return fallback
    }

    var fingerprint: String {
        "\(filename)|\(mimeType)|\(sizeBytes)|\(sha256Hex)"
    }

    var isImage: Bool {
        mimeType.lowercased().hasPrefix("image/")
    }

    var rawData: Data? {
        thumbnailData ?? inlineData
    }

    var thumbnailBase64: String? {
        guard isImage, let data = thumbnailData ?? (inlineData.flatMap { $0.count <= 256 * 1024 ? $0 : nil }) else {
            return nil
        }
        return data.base64EncodedString()
    }
}

struct BridgeMessageAttachment: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let filename: String
    let mimeType: String?
    let sizeBytes: Int?
    let url: String?
    let thumbnailBase64: String?

    private enum CodingKeys: String, CodingKey {
        case id, filename, url
        case mimeType = "mime_type"
        case sizeBytes = "size_bytes"
        case thumbnailBase64 = "thumbnail_base64"
    }

    init(
        id: String = UUID().uuidString,
        filename: String,
        mimeType: String? = nil,
        sizeBytes: Int? = nil,
        url: String? = nil,
        thumbnailBase64: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.url = url
        self.thumbnailBase64 = thumbnailBase64
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let filename = try container.decodeIfPresent(String.self, forKey: .filename) ?? "file"
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? "\(filename)-\(UUID().uuidString)"
        self.filename = filename
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        self.sizeBytes = try container.decodeIfPresent(Int.self, forKey: .sizeBytes)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.thumbnailBase64 = try container.decodeIfPresent(String.self, forKey: .thumbnailBase64)
    }

    var isImage: Bool {
        if let mime = mimeType?.lowercased(), mime.hasPrefix("image/") {
            return true
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "heic", "webp", "gif"].contains(ext)
    }

    var thumbnailData: Data? {
        guard let thumbnailBase64, !thumbnailBase64.isEmpty else { return nil }
        return Data(base64Encoded: thumbnailBase64)
    }
}

extension BridgeClient {
    struct UploadedAttachmentReceipt: Decodable {
        let attachmentID: String
        let filename: String
        let mimeType: String
        let sha256: String

        private enum CodingKeys: String, CodingKey {
            case attachmentID = "attachment_id"
            case filename
            case mimeType = "mime_type"
            case sha256
        }
    }

    func uploadAttachment(
        base: URL,
        grantVersion: String,
        agentID: String,
        originID: String,
        index: Int,
        item: BridgeAttachmentPayload,
        verifyStoreGrant: Bool = true
    ) async throws -> UploadedAttachmentReceipt {
        let safeFilename = try BridgeAttachmentPayload.sanitizedFilename(item.filename)
        let encodedName = BridgeAttachmentPayload.percentEncodedHeaderFilename(safeFilename)
        let path = "/api/mobile/v1/agents/\(agentID)/attachments"
        let retries = 3
        for attempt in 0...retries {
            try Task.checkCancellation()
            var request = try buildRequest(
                base: base,
                method: "POST",
                path: path,
                grantVersion: grantVersion,
                jsonBody: nil,
                timeoutInterval: 120
            )
            request.setValue(item.mimeType, forHTTPHeaderField: "Content-Type")
            request.setValue(originID, forHTTPHeaderField: "mobile-origin-id")
            request.setValue(String(index), forHTTPHeaderField: "mobile-attachment-index")
            request.setValue(encodedName, forHTTPHeaderField: "mobile-attachment-name")
            request.setValue(String(item.sizeBytes), forHTTPHeaderField: "Content-Length")

            let (data, response): (Data, URLResponse)
            do {
                if let fileURL = item.fileURL {
                    if let fileUploadTransport {
                        (data, response) = try await fileUploadTransport(request, fileURL)
                    } else if usesCustomTransport {
                        request.httpBodyStream = InputStream(url: fileURL)
                        (data, response) = try await transport(request)
                    } else {
                        #if os(Linux)
                        request.httpBodyStream = InputStream(url: fileURL)
                        (data, response) = try await BridgeClient.uploadSession.data(for: request)
                        #else
                        (data, response) = try await BridgeClient.uploadSession.upload(for: request, fromFile: fileURL)
                        #endif
                    }
                } else if let inlineData = item.inlineData {
                    request.httpBody = inlineData
                    (data, response) = try await transport(request)
                } else {
                    throw BridgeError.invalidInput
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw urlError
            } catch let urlError as URLError where urlError.code == .timedOut || urlError.code == .networkConnectionLost {
                throw BridgeError.timedOut
            } catch {
                throw BridgeError.unreachable
            }
            guard let http = response as? HTTPURLResponse else {
                throw BridgeError.invalidResponse
            }
            if http.statusCode == 503 {
                guard attempt < retries else { throw BridgeError.serviceUnavailable }
                try await Task.sleep(for: retryDelay)
                if verifyStoreGrant, await store.current().grantVersion != grantVersion {
                    throw BridgeError.notPaired
                }
                continue
            }
            guard http.statusCode == 200 || http.statusCode == 201 else {
                throw await handleFailure(status: http.statusCode, data: data)
            }
            guard let receipt = try? JSONDecoder().decode(UploadedAttachmentReceipt.self, from: data) else {
                throw BridgeError.invalidResponse
            }
            return receipt
        }
        throw BridgeError.serviceUnavailable
    }
}
