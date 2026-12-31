import Foundation
import Observation
import os
import UniformTypeIdentifiers

enum ShareDirectSendResult: Equatable, Sendable {
    case delivered
    case offlineFallback
    case revoked
    case failed
    case cancelled
}

protocol ShareDirectSending: Sendable {
    func send(
        item: SharedHandoffItem,
        bridgeURL: String,
        attachmentURLs: [String: URL]
    ) async -> ShareDirectSendResult
}

struct BridgeShareDirectSender: ShareDirectSending {
    private let client: BridgeClient

    init(client: BridgeClient = BridgeClient(keyStore: KeychainBridgeKeyStore(canCreate: false))) {
        self.client = client
    }

    func send(
        item: SharedHandoffItem,
        bridgeURL: String,
        attachmentURLs: [String: URL]
    ) async -> ShareDirectSendResult {
        do {
            try Task.checkCancellation()
            let specs = item.attachments.compactMap { attachment -> (String, String, URL)? in
                guard let url = attachmentURLs[attachment.storedName] else { return nil }
                return (attachment.filename, attachment.mimeType, url)
            }
            guard specs.count == item.attachments.count else {
                return .failed
            }
            let hashTask = Task.detached(priority: .userInitiated) {
                try specs.map { filename, mimeType, fileURL in
                    try BridgeAttachmentPayload(filename: filename, mimeType: mimeType, fileURL: fileURL)
                }
            }
            let payloads = try await withTaskCancellationHandler {
                try await hashTask.value
            } onCancel: {
                hashTask.cancel()
            }
            try Task.checkCancellation()
            _ = try await client.sendSharedMessage(
                bridgeURL: bridgeURL,
                grantVersion: item.grantVersion,
                agentID: item.agentID,
                text: item.messageText,
                originID: item.id,
                channelID: item.channelID,
                attachments: payloads
            )
            return .delivered
        } catch is CancellationError {
            return .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .cancelled
        } catch let error as BridgeError {
            switch error {
            case .unauthorized:
                return .revoked
            case .unreachable, .timedOut, .deliveryUnknown, .rateLimited, .unavailable,
                 .serviceUnavailable, .storageFailed, .notPaired:
                return .offlineFallback
            default:
                return .failed
            }
        } catch is URLError {
            return .offlineFallback
        } catch {
            return .failed
        }
    }
}

@MainActor
@Observable
final class ShareModel {
    enum Phase: Equatable {
        case loading
        case ready
        case storageUnavailable
        case noAgents
        case nothingToShare
        case queuedOffline
        case revoked
    }

    private(set) var phase = Phase.loading
    private(set) var agents: [SharedAgentEntry] = []
    private(set) var text: String?
    private(set) var url: String?
    private(set) var attachments: [SharedAttachment] = []
    private(set) var skippedCount = 0
    private(set) var isSending = false
    var selectedAgentID = ""
    var note = ""
    var saveFailed = false
    var sendFailed = false

    @ObservationIgnored var onFinish: () -> Void = {}
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored private let store: SharedWidgetStore
    @ObservationIgnored private let directSender: any ShareDirectSending
    @ObservationIgnored private let itemID = UUID().uuidString
    @ObservationIgnored private var grantVersion = ""
    @ObservationIgnored private var bridgeURL: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var providerProgress: Progress?

    init(
        store: SharedWidgetStore = .live(),
        directSender: any ShareDirectSending = BridgeShareDirectSender()
    ) {
        self.store = store
        self.directSender = directSender
    }

    var canSaveDraft: Bool { attachments.isEmpty }
    var canAttemptDirectSend: Bool { bridgeURL?.nonBlank != nil }

    @discardableResult
    func start(_ items: [NSExtensionItem]) -> Task<Void, Never> {
        let task = Task {
            await load(items)
            if Task.isCancelled { store.discardStaging(id: itemID) }
        }
        loadTask = task
        return task
    }

    private func load(_ items: [NSExtensionItem]) async {
        guard store.isShared else {
            phase = .storageUnavailable
            return
        }
        let snapshot = store.loadSnapshot()
        agents = snapshot?.agents ?? []
        guard let snapshot, let first = agents.first else {
            phase = .noAgents
            return
        }
        grantVersion = snapshot.grantVersion
        bridgeURL = snapshot.bridgeURL?.nonBlank
        selectedAgentID = first.id

        for item in items {
            for provider in item.attachments ?? [] {
                guard !Task.isCancelled else { return }
                await load(provider)
            }
            if text == nil, let content = item.attributedContentText?.string.nonBlank {
                text = content
            }
        }
        guard !Task.isCancelled else { return }
        phase = text == nil && url == nil && attachments.isEmpty && skippedCount == 0 ? .nothingToShare : .ready
    }

    var hasContent: Bool {
        text != nil || url != nil || !attachments.isEmpty
    }

    func cancel() {
        loadTask?.cancel()
        sendTask?.cancel()
        providerProgress?.cancel()
        isSending = false
        store.discardStaging(id: itemID)
        onCancel()
    }

    func dismissAfterQueue() {
        onFinish()
    }

    @discardableResult
    func sendNow() -> Task<Void, Never>? {
        guard !isSending, hasContent, let item = makeHandoffItem(.sendOnOpen) else { return nil }
        guard let bridgeURL else {
            queueForOpen(item)
            return nil
        }
        sendFailed = false
        isSending = true
        let attachmentURLs = Dictionary(
            uniqueKeysWithValues: item.attachments.map {
                ($0.storedName, store.stagingAttachmentURL($0, id: item.id))
            }
        )
        let sender = directSender
        let task = Task { @MainActor in
            let result = await sender.send(item: item, bridgeURL: bridgeURL, attachmentURLs: attachmentURLs)
            isSending = false
            guard !Task.isCancelled else { return }
            switch result {
            case .delivered:
                store.discardStaging(id: item.id)
                onFinish()
            case .offlineFallback:
                queueForOpen(item)
            case .revoked:
                store.discardStaging(id: item.id)
                store.clear(matchingGrantVersion: item.grantVersion)
                phase = .revoked
            case .failed:
                sendFailed = true
            case .cancelled:
                break
            }
        }
        sendTask = task
        return task
    }

    func save(_ delivery: SharedHandoffItem.Delivery) {
        guard !isSending, let item = makeHandoffItem(delivery) else { return }
        do {
            try store.enqueue(item)
            onFinish()
        } catch {
            saveFailed = true
        }
    }

    private func queueForOpen(_ item: SharedHandoffItem) {
        do {
            try store.enqueue(item)
            phase = .queuedOffline
        } catch {
            saveFailed = true
        }
    }

    private func makeHandoffItem(_ delivery: SharedHandoffItem.Delivery) -> SharedHandoffItem? {
        guard let agent = agents.first(where: { $0.id == selectedAgentID }) else { return nil }
        return SharedHandoffItem(
            id: itemID,
            grantVersion: grantVersion,
            createdAt: Date(),
            agentID: agent.id,
            channelID: agent.channelID,
            agentName: agent.name,
            text: text,
            url: url,
            note: note.nonBlank,
            attachments: attachments,
            delivery: delivery
        )
    }

    private func load(_ provider: NSItemProvider) async {
        let isFile = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        if !isFile, provider.canLoadObject(ofClass: URL.self) {
            let loaded: URL? = await withCheckedContinuation { continuation in
                providerProgress = provider.loadObject(ofClass: URL.self) { value, _ in continuation.resume(returning: value) }
            }
            url = url ?? loaded?.absoluteString
        } else if !isFile, provider.canLoadObject(ofClass: String.self) {
            let loaded: String? = await withCheckedContinuation { continuation in
                providerProgress = provider.loadObject(ofClass: String.self) { value, _ in continuation.resume(returning: value) }
            }
            text = text ?? loaded?.nonBlank
        } else {
            await loadFile(provider)
        }
    }

    private func loadFile(_ provider: NSItemProvider) async {
        let type = provider.registeredTypeIdentifiers
            .compactMap { UTType($0) }
            .first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
        guard let type,
              let staging = try? store.makeStagingDirectory(id: itemID) else {
            skippedCount += 1
            return
        }
        let suggestedName = provider.suggestedName
        let storedName = "file-\(attachments.count)"
        let destination = staging.appendingPathComponent(storedName)
        let filename: String? = await withCheckedContinuation { continuation in
            let finished = OSAllocatedUnfairLock(initialState: false)
            providerProgress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { source, _ in
                let isFirst = finished.withLock { done in
                    defer { done = true }
                    return !done
                }
                guard isFirst else { return }
                continuation.resume(returning: Self.copy(source, to: destination, suggestedName: suggestedName, type: type))
            }
        }
        guard let filename else {
            skippedCount += 1
            return
        }
        let mimeType = UTType(filenameExtension: (filename as NSString).pathExtension)?.preferredMIMEType
            ?? type.preferredMIMEType ?? "application/octet-stream"
        attachments.append(SharedAttachment(filename: filename, storedName: storedName, mimeType: mimeType))
    }

    private nonisolated static func copy(_ source: URL?, to destination: URL, suggestedName: String?, type: UTType) -> String? {
        guard let source,
              let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0,
              (try? FileManager.default.copyItem(at: source, to: destination)) != nil else { return nil }
        var name = (suggestedName?.nonBlank ?? source.lastPathComponent)
            .components(separatedBy: CharacterSet(charactersIn: "/\\").union(.controlCharacters))
            .joined(separator: "-")
        while name.contains("..") {
            name = name.replacingOccurrences(of: "..", with: ".")
        }
        let fileExtension = source.pathExtension.nonBlank ?? type.preferredFilenameExtension
        if (name as NSString).pathExtension.isEmpty, let fileExtension {
            name += ".\(fileExtension)"
        }
        return name
    }
}

private extension String {
    var nonBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
