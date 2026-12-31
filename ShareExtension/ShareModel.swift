import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class ShareModel {
    enum Phase: Equatable {
        case loading
        case ready
        case storageUnavailable
        case noAgents
        case nothingToShare
    }

    private(set) var phase = Phase.loading
    private(set) var agents: [SharedAgentEntry] = []
    private(set) var text: String?
    private(set) var url: String?
    private(set) var attachments: [SharedAttachment] = []
    private(set) var skippedCount = 0
    var selectedAgentID = ""
    var note = ""
    var saveFailed = false

    @ObservationIgnored var onFinish: () -> Void = {}
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored private let store: SharedWidgetStore
    @ObservationIgnored private let itemID = UUID().uuidString
    @ObservationIgnored private var grantVersion = ""
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var providerProgress: Progress?

    init(store: SharedWidgetStore = .live()) {
        self.store = store
    }

    var canSaveDraft: Bool { attachments.isEmpty }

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
        providerProgress?.cancel()
        store.discardStaging(id: itemID)
        onCancel()
    }

    func save(_ delivery: SharedHandoffItem.Delivery) {
        guard let agent = agents.first(where: { $0.id == selectedAgentID }) else { return }
        let item = SharedHandoffItem(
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
        do {
            try store.enqueue(item)
            onFinish()
        } catch {
            saveFailed = true
        }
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
        guard attachments.count < SharedAttachment.maxCount, let type,
              let staging = try? store.makeStagingDirectory(id: itemID) else {
            skippedCount += 1
            return
        }
        let suggestedName = provider.suggestedName
        let storedName = "file-\(attachments.count)"
        let destination = staging.appendingPathComponent(storedName)
        let filename: String? = await withCheckedContinuation { continuation in
            providerProgress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { source, _ in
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
              size > 0, size <= SharedAttachment.maxBytes,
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
