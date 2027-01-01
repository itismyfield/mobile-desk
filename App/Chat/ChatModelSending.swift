import SwiftUI

struct ModelChoice: Equatable {
    let model: String?
    let previousModel: String?
    let previousModelKnown: Bool
}

extension ChatModel {
    func scheduleDraftPersist(_ text: String) {
        guard !isDemo, let ids = activeConversationIDs else { return }
        let key = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        let currentAttachments = attachmentsByConversation[key] ?? pendingAttachments
        draftSaveTask?.cancel()
        draftSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await client.setDraft(text, agentID: ids.agentID, channelID: ids.channelID)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = await client.pendingRetry(agentID: ids.agentID, channelID: ids.channelID),
               existing.text != trimmed || (!currentAttachments.isEmpty && existing.attachmentDigests != currentAttachments.map(\.fingerprint)) {
                await client.setPendingRetry(nil, agentID: ids.agentID, channelID: ids.channelID)
            }
        }
    }

    func appendToDraft(_ addition: String, target: ChatNavigationTarget) async -> Bool {
        guard !isDemo else { return false }
        let key = BridgeClient.conversationKey(agentID: target.agentID, channelID: target.channelID)
        if currentConversationKey == key {
            draft = SharedHandoffItem.mergedDraft(existing: draft, adding: addition)
            return await client.setDraft(draft, agentID: target.agentID, channelID: target.channelID)
        }
        let saved = await client.updateDraft(agentID: target.agentID, channelID: target.channelID) {
            SharedHandoffItem.mergedDraft(existing: $0, adding: addition)
        }
        if saved, currentConversationKey == key {
            draft = SharedHandoffItem.mergedDraft(existing: draft, adding: addition)
        }
        return saved
    }

    func sendDraft() {
        guard !isDemo, let ids = activeConversationIDs, !stoppingReply, !startingNewConversation else { return }
        let conversationKey = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        guard !inFlightSendsByConversation.contains(conversationKey) else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentsToSend = pendingAttachments
        guard !text.isEmpty || !attachmentsToSend.isEmpty else { return }

        onEvent(.endEditing)
        onEvent(.stopVoice)
        inFlightSendsByConversation.insert(conversationKey)
        notice = nil

        let priorAssistantIDs = Set(messages.filter { $0.role == "assistant" }.map(\.id))
        let sendTaskID = UUID()
        let sendGrantVersion = grantVersion
        let sendControlToken = conversationControlTokens[conversationKey, default: 0]

        sendTasks[sendTaskID] = Task {
            defer {
                sendTasks.removeValue(forKey: sendTaskID)
                inFlightSendsByConversation.remove(conversationKey)
            }
            let existingRetry = await client.pendingRetry(agentID: ids.agentID, channelID: ids.channelID)
            let retryRecord = BridgeClient.resolveRetryOriginID(
                existing: existingRetry,
                text: text,
                attachments: attachmentsToSend
            )
            await client.setPendingRetry(retryRecord, agentID: ids.agentID, channelID: ids.channelID)

            let receipt: BridgeSendReceipt
            do {
                receipt = try await client.sendMessage(
                    agentID: ids.agentID,
                    text: text,
                    originID: retryRecord.originID,
                    channelID: ids.channelID,
                    attachments: attachmentsToSend
                )
            } catch BridgeError.unauthorized {
                onEvent(.sendFailed)
                await clearLocalState(clearStore: true)
                notice = "deviceDenied"
                return
            } catch BridgeError.forbidden, BridgeError.notFound {
                onEvent(.sendFailed)
                if currentConversationKey == conversationKey {
                    clearInaccessibleConversation(agentID: ids.agentID, channelID: ids.channelID)
                    notice = "bridgeSelectedAgentUnavailable"
                }
                return
            } catch BridgeError.payloadTooLarge {
                onEvent(.sendFailed)
                if currentConversationKey == conversationKey {
                    notice = "chatAttachmentPayloadTooLarge"
                }
                return
            } catch BridgeError.invalidInput {
                onEvent(.sendFailed)
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendInvalid"
                }
                return
            } catch BridgeError.conflict {
                onEvent(.sendFailed)
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendConflict"
                }
                return
            } catch BridgeError.rateLimited {
                onEvent(.sendFailed)
                if currentConversationKey == conversationKey {
                    notice = "bridgeRateLimited"
                }
                return
            } catch BridgeError.timedOut, BridgeError.deliveryUnknown {
                onEvent(.sendFailed)
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendUnconfirmed"
                }
                return
            } catch where Self.isCancellation(error) {
                return
            } catch {
                onEvent(.sendFailed)
                if Self.isTransportOffline(error) {
                    offlineCache = true
                }
                if currentConversationKey == conversationKey {
                    notice = "bridgeSendFailed"
                }
                return
            }

            offlineCache = false
            onEvent(.sent)
            let sentIDs = Set(attachmentsToSend.map(\.id))
            let baseAttachments = currentConversationKey == conversationKey
                ? pendingAttachments
                : (attachmentsByConversation[conversationKey] ?? [])
            let remainingAttachments = baseAttachments
                .filter { !sentIDs.contains($0.id) }
            if remainingAttachments.isEmpty {
                attachmentsByConversation.removeValue(forKey: conversationKey)
            } else {
                attachmentsByConversation[conversationKey] = remainingAttachments
            }
            if currentConversationKey == conversationKey {
                draft = BridgeClient.draftAfterSending(text, from: draft)
                pendingAttachments = remainingAttachments
            }
            for item in attachmentsToSend {
                Self.removeStagedFileIfNeeded(item.fileURL)
            }
            await client.updateDraft(agentID: ids.agentID, channelID: ids.channelID) {
                BridgeClient.draftAfterSending(text, from: $0)
            }
            await client.setPendingRetry(nil, agentID: ids.agentID, channelID: ids.channelID)

            let resolvedTurnID = receipt.turnID.flatMap { $0.isEmpty ? nil : $0 }
            let bubbleTurnID = resolvedTurnID ?? receipt.originID
            let displayAttachments = attachmentsToSend.map { item in
                BridgeMessageAttachment(
                    id: item.id,
                    filename: item.filename,
                    mimeType: item.mimeType,
                    sizeBytes: item.sizeBytes,
                    url: nil,
                    thumbnailBase64: item.thumbnailBase64
                )
            }
            let userMessage = BridgeMessage(
                id: "\(bubbleTurnID):user",
                turnID: bubbleTurnID,
                role: "user",
                text: text,
                createdAt: ISO8601DateFormatter().string(from: Date()),
                channelID: ids.channelID,
                model: nil,
                attachments: displayAttachments
            )
            let pending = PendingTurn(
                agentID: ids.agentID,
                channelID: ids.channelID,
                originID: receipt.originID,
                turnID: resolvedTurnID,
                userMessage: userMessage,
                priorAssistantIDs: priorAssistantIDs
            )
            guard !Task.isCancelled,
                  grantVersion != nil,
                  grantVersion == sendGrantVersion,
                  conversationControlTokens[conversationKey, default: 0] == sendControlToken else {
                return
            }
            pendingTurns.append(pending)
            if currentConversationKey == conversationKey {
                scroll.isNearBottom = true
                scroll.hasUnreadBelow = false
                messages = mergeMessages(messages, agentID: ids.agentID, channelID: ids.channelID)
                scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: true)
                startReplyPolling(agentID: ids.agentID, channelID: ids.channelID, pending: pending)
            }
        }
    }

    func startReplyPolling(agentID: String, channelID: String?, pending: PendingTurn) {
        pollTask?.cancel()
        waitingForReply = true
        let token = conversationSwitchToken
        pollTask = Task {
            defer {
                if !Task.isCancelled {
                    waitingForReply = false
                }
            }
            let signalResult = await waitForTaskFinishedSignal(
                agentID: agentID,
                channelID: channelID,
                turnID: pending.turnID,
                token: token
            )
            if Task.isCancelled { return }
            switch signalResult {
            case .unauthorized:
                await clearLocalState(clearStore: true)
                notice = "deviceDenied"
                return
            case .inaccessible:
                guard selectedAgentID == agentID,
                      selectedChannelID == channelID,
                      conversationSwitchToken == token else { return }
                clearInaccessibleConversation(agentID: agentID, channelID: channelID)
                notice = "bridgeSelectedAgentUnavailable"
                return
            case .finished, .fallbackPolling:
                break
            }

            for attempt in 0..<30 {
                if attempt > 0 {
                    try? await Task.sleep(for: replyPollInterval)
                    if Task.isCancelled { return }
                }
                do {
                    let page = try await client.fetchMessages(agentID: agentID, channelID: channelID)
                    guard selectedAgentID == agentID,
                          selectedChannelID == channelID,
                          conversationSwitchToken == token else {
                        return
                    }
                    offlineCache = false
                    nextBefore = page.nextBefore
                    if let reply = findNewAssistantReply(in: page.messages, pending: pending) {
                        let merged = mergeMessages(
                            page.messages,
                            preservingOlderFrom: messages,
                            agentID: agentID,
                            channelID: channelID
                        )
                        applyUpdatedMessages(merged, preserveReadingPosition: true)
                        notice = nil
                        onEvent(.replyArrived(reply.text))
                        return
                    }
                    let merged = mergeMessages(
                        page.messages,
                        preservingOlderFrom: messages,
                        agentID: agentID,
                        channelID: channelID
                    )
                    applyUpdatedMessages(merged, preserveReadingPosition: true)
                } catch BridgeError.unauthorized {
                    await clearLocalState(clearStore: true)
                    notice = "deviceDenied"
                    return
                } catch BridgeError.forbidden, BridgeError.notFound {
                    guard selectedAgentID == agentID,
                          selectedChannelID == channelID,
                          conversationSwitchToken == token else { return }
                    clearInaccessibleConversation(agentID: agentID, channelID: channelID)
                    notice = "bridgeSelectedAgentUnavailable"
                    return
                } catch where Self.isCancellation(error) {
                    return
                } catch {
                    if Self.isTransportOffline(error) {
                        offlineCache = true
                    }
                    notice = "bridgePostSendRefreshFailed"
                    return
                }
            }
            notice = "bridgeReplyPending"
        }
    }

    private enum ReplySignalOutcome: Equatable {
        case finished
        case fallbackPolling
        case unauthorized
        case inaccessible
    }

    private func waitForTaskFinishedSignal(
        agentID: String,
        channelID: String?,
        turnID: String?,
        token: Int
    ) async -> ReplySignalOutcome {
        let bridgeClient = client
        let outcome: ReplySignalOutcome
        do {
            let (status, bytes) = try await bridgeClient.openTaskEventStream(
                inCall: false,
                watchAgentID: agentID,
                watchChannelID: channelID,
                watchTurnID: turnID
            )
            if status == 401 {
                outcome = .unauthorized
            } else if status == 403 {
                outcome = .inaccessible
            } else if status == 200 {
                var decoder = BridgeTaskEventLineDecoder()
                var parser = BridgeTaskEventSSEParser()
                var resolved: ReplySignalOutcome = .fallbackPolling
                for try await byte in bytes {
                    if Task.isCancelled {
                        resolved = .fallbackPolling
                        break
                    }
                    if let line = decoder.append(byte),
                       let event = parser.feedLine(line),
                       Self.matchesTurnFinished(event, agentID: agentID, channelID: channelID, turnID: turnID) {
                        resolved = .finished
                        break
                    }
                }
                if resolved != .finished,
                   let trailing = decoder.flush(),
                   let event = parser.feedLine(trailing),
                   Self.matchesTurnFinished(event, agentID: agentID, channelID: channelID, turnID: turnID) {
                    resolved = .finished
                }
                if resolved != .finished,
                   let finalEvent = parser.finish(),
                   Self.matchesTurnFinished(finalEvent, agentID: agentID, channelID: channelID, turnID: turnID) {
                    resolved = .finished
                }
                outcome = resolved
            } else {
                outcome = .fallbackPolling
            }
        } catch BridgeError.unauthorized {
            outcome = .unauthorized
        } catch BridgeError.forbidden {
            outcome = .inaccessible
        } catch {
            outcome = .fallbackPolling
        }
        guard selectedAgentID == agentID,
              selectedChannelID == channelID,
              conversationSwitchToken == token else {
            return .fallbackPolling
        }
        return outcome
    }

    nonisolated private static func matchesTurnFinished(
        _ event: BridgeTaskFinishedEvent,
        agentID: String,
        channelID: String?,
        turnID: String?
    ) -> Bool {
        guard event.source == "agent_turn", event.agentID == agentID else { return false }
        let expectedChannel = channelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let eventChannel = event.channelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let expectedChannel, !expectedChannel.isEmpty,
           let eventChannel, !eventChannel.isEmpty,
           expectedChannel != eventChannel {
            return false
        }
        if let turnID, !turnID.isEmpty,
           let eventTurnID = event.turnID, !eventTurnID.isEmpty,
           turnID != eventTurnID {
            return false
        }
        return true
    }

    func cancelWaiting() {
        pollTask?.cancel()
        pollTask = nil
        scroll.stopSettling()
        scroll.resetGeometry()
        waitingForReply = false
        notice = "bridgeReplyPending"
    }

    func refreshConversationSettings(
        agentID: String,
        channelID: String?,
        expectedToken: Int? = nil
    ) {
        guard !isDemo else { return }
        let token = expectedToken ?? conversationSwitchToken
        let startGrant = grantVersion
        let startRevision = modelSettingsRevision
        settingsWork?.cancel()
        settingsWork = Task {
            do {
                let fetched = try await client.fetchConversationSettings(
                    agentID: agentID,
                    channelID: channelID
                )
                guard !Task.isCancelled,
                      conversationSwitchToken == token,
                      grantVersion == startGrant,
                      modelSettingsRevision == startRevision,
                      selectedAgentID == agentID,
                      selectedChannelID == channelID else {
                    return
                }
                conversationSettings = applyingModelChoice(to: fetched, agentID: agentID, channelID: channelID)
            } catch BridgeError.unauthorized {
                guard !Task.isCancelled, grantVersion == startGrant else { return }
                await clearLocalState(clearStore: true)
                notice = "deviceDenied"
            } catch {
                return
            }
        }
    }

    private func applyingModelChoice(
        to fetched: BridgeConversationSettings,
        agentID: String,
        channelID: String?
    ) -> BridgeConversationSettings {
        let key = BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
        guard let choice = modelChoices[key] else { return fetched }
        guard !choice.previousModelKnown || fetched.model == choice.model || fetched.model == choice.previousModel else {
            modelChoices[key] = nil
            return fetched
        }
        modelChoices[key] = ModelChoice(model: choice.model, previousModel: fetched.model, previousModelKnown: true)
        return fetched.replacing(model: choice.model, activeTurn: fetched.activeTurn)
    }

    @discardableResult
    func stopActiveReply() async -> Bool {
        if isDemo {
            waitingForReply = false
            if let existing = conversationSettings {
                conversationSettings = existing.withoutActiveTurn
            }
            notice = "chatStopReplySucceeded"
            return true
        }
        guard let ids = activeConversationIDs, !stoppingReply else { return false }
        let token = conversationSwitchToken
        let startGrant = grantVersion
        let requestID = UUID()
        let conversationKey = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        let originsToStop = Set(
            pendingTurns
                .filter { $0.agentID == ids.agentID && $0.channelID == ids.channelID }
                .map(\.originID)
        )
        activeStopRequestID = requestID
        stoppingReply = true
        defer {
            if activeStopRequestID == requestID {
                activeStopRequestID = nil
                stoppingReply = false
            }
        }
        do {
            let result = try await client.stopAgentReply(agentID: ids.agentID, channelID: ids.channelID)
            guard grantVersion == startGrant else { return false }
            conversationControlTokens[conversationKey, default: 0] += 1
            pendingTurns.removeAll {
                $0.agentID == ids.agentID && $0.channelID == ids.channelID && originsToStop.contains($0.originID)
            }
            guard conversationSwitchToken == token else { return true }
            let stillHasPending = pendingTurns.contains { $0.agentID == ids.agentID && $0.channelID == ids.channelID }
            if !stillHasPending {
                pollTask?.cancel()
                pollTask = nil
                waitingForReply = false
            }
            if let existing = conversationSettings,
               existing.agentID == ids.agentID {
                conversationSettings = existing.withoutActiveTurn
            }
            let outcomeNotice: LocalizedStringKey = result.stopped ? "chatStopReplySucceeded" : "chatStopReplyAlreadyIdle"
            await fetchRemoteMessages(
                agentID: ids.agentID,
                channelID: ids.channelID,
                preserveReadingPosition: true,
                expectedToken: token
            )
            if conversationSwitchToken == token, grantVersion == startGrant, notice == nil {
                notice = outcomeNotice
            }
            return true
        } catch BridgeError.unauthorized {
            guard grantVersion == startGrant else { return false }
            await clearLocalState(clearStore: true)
            notice = "deviceDenied"
            return false
        } catch BridgeError.forbidden, BridgeError.notFound {
            guard conversationSwitchToken == token, grantVersion == startGrant else { return false }
            clearInaccessibleConversation(agentID: ids.agentID, channelID: ids.channelID)
            notice = "bridgeSelectedAgentUnavailable"
            return false
        } catch where Self.isCancellation(error) {
            return false
        } catch {
            if conversationSwitchToken == token, grantVersion == startGrant {
                if Self.isTransportOffline(error) {
                    offlineCache = true
                }
                notice = "chatStopReplyFailed"
            }
            return false
        }
    }

    @discardableResult
    func startNewConversation() async -> Bool {
        if isDemo {
            waitingForReply = false
            notice = "chatNewConversationStarted"
            return true
        }
        guard let ids = activeConversationIDs, !startingNewConversation else { return false }
        let token = conversationSwitchToken
        let startGrant = grantVersion
        let requestID = UUID()
        let conversationKey = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
        let originsToClear = Set(
            pendingTurns
                .filter { $0.agentID == ids.agentID && $0.channelID == ids.channelID }
                .map(\.originID)
        )
        activeNewConversationRequestID = requestID
        startingNewConversation = true
        defer {
            if activeNewConversationRequestID == requestID {
                activeNewConversationRequestID = nil
                startingNewConversation = false
            }
        }
        do {
            let result = try await client.startNewConversation(agentID: ids.agentID, channelID: ids.channelID)
            guard grantVersion == startGrant else { return false }
            guard result.cleared else {
                if conversationSwitchToken == token {
                    notice = "chatNewConversationFailed"
                }
                return false
            }
            conversationControlTokens[conversationKey, default: 0] += 1
            pendingTurns.removeAll {
                $0.agentID == ids.agentID && $0.channelID == ids.channelID && originsToClear.contains($0.originID)
            }
            guard conversationSwitchToken == token else { return true }
            let stillHasPending = pendingTurns.contains { $0.agentID == ids.agentID && $0.channelID == ids.channelID }
            if !stillHasPending {
                pollTask?.cancel()
                pollTask = nil
                waitingForReply = false
            }
            if let existing = conversationSettings,
               existing.agentID == ids.agentID {
                conversationSettings = existing.withoutActiveTurn
            }
            await fetchRemoteMessages(
                agentID: ids.agentID,
                channelID: ids.channelID,
                preserveReadingPosition: false,
                expectedToken: token
            )
            if conversationSwitchToken == token, grantVersion == startGrant, notice == nil {
                notice = "chatNewConversationStarted"
            }
            return true
        } catch BridgeError.unauthorized {
            guard grantVersion == startGrant else { return false }
            await clearLocalState(clearStore: true)
            notice = "deviceDenied"
            return false
        } catch BridgeError.forbidden, BridgeError.notFound {
            guard conversationSwitchToken == token, grantVersion == startGrant else { return false }
            clearInaccessibleConversation(agentID: ids.agentID, channelID: ids.channelID)
            notice = "bridgeSelectedAgentUnavailable"
            return false
        } catch where Self.isCancellation(error) {
            return false
        } catch {
            if conversationSwitchToken == token, grantVersion == startGrant {
                if Self.isTransportOffline(error) {
                    offlineCache = true
                }
                notice = "chatNewConversationFailed"
            }
            return false
        }
    }

    @discardableResult
    func changeConversationModel(to selector: String) async -> Bool {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isDemo {
            let effective = trimmed.caseInsensitiveCompare("default") == .orderedSame ? nil : trimmed
            let existing = conversationSettings
            let baseModels = existing?.availableModels ?? availableConversationModels
            var models = baseModels
            if let effective, !models.contains(where: { $0.caseInsensitiveCompare(effective) == .orderedSame }) {
                models.append(effective)
            }
            conversationSettings = BridgeConversationSettings(
                agentID: selectedAgentID ?? "alpha",
                channelID: selectedChannelID,
                provider: existing?.provider ?? "claude",
                model: effective,
                availableModels: models,
                activeTurn: existing?.activeTurn ?? false
            )
            notice = "chatModelChangedApplied"
            return true
        }
        guard let ids = activeConversationIDs, !changingModel else { return false }
        let token = conversationSwitchToken
        let startGrant = grantVersion
        let requestID = UUID()
        settingsWork?.cancel()
        settingsWork = nil
        modelSettingsRevision += 1
        activeModelChangeRequestID = requestID
        changingModel = true
        defer {
            if activeModelChangeRequestID == requestID {
                activeModelChangeRequestID = nil
                changingModel = false
            }
        }
        do {
            let result = try await client.changeConversationModel(
                agentID: ids.agentID,
                channelID: ids.channelID,
                model: trimmed
            )
            guard conversationSwitchToken == token, grantVersion == startGrant else { return false }
            settingsWork?.cancel()
            settingsWork = nil
            modelSettingsRevision += 1
            let earlierChoice = chosenConversationModel
            modelChoices[BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)] = ModelChoice(
                model: result.model,
                previousModel: earlierChoice.map(\.previousModel) ?? conversationSettings?.model,
                previousModelKnown: earlierChoice?.previousModelKnown ?? (conversationSettings != nil)
            )
            var models = availableConversationModels
            if let effective = result.model,
               !effective.isEmpty,
               !models.contains(where: { $0.caseInsensitiveCompare(effective) == .orderedSame }) {
                models.append(effective)
            }
            conversationSettings = BridgeConversationSettings(
                agentID: ids.agentID,
                channelID: result.channelID ?? ids.channelID,
                provider: result.provider,
                model: result.model,
                availableModels: models,
                activeTurn: conversationSettings?.activeTurn ?? false
            )
            switch result.outcome {
            case "deferred":
                notice = "chatModelChangedDeferred"
            case "unchanged":
                notice = "chatModelUnchanged"
            default:
                notice = "chatModelChangedApplied"
            }
            return true
        } catch BridgeError.unauthorized {
            guard grantVersion == startGrant else { return false }
            await clearLocalState(clearStore: true)
            notice = "deviceDenied"
            return false
        } catch BridgeError.forbidden, BridgeError.notFound {
            guard conversationSwitchToken == token, grantVersion == startGrant else { return false }
            clearInaccessibleConversation(agentID: ids.agentID, channelID: ids.channelID)
            notice = "bridgeSelectedAgentUnavailable"
            return false
        } catch where Self.isCancellation(error) {
            return false
        } catch {
            if conversationSwitchToken == token, grantVersion == startGrant {
                if Self.isTransportOffline(error) {
                    offlineCache = true
                }
                notice = "chatModelChangeFailed"
            }
            return false
        }
    }

    func removePendingAttachment(id: String) {
        let removed = pendingAttachments.filter { $0.id == id }
        pendingAttachments.removeAll { $0.id == id }
        for item in removed {
            Self.removeStagedFileIfNeeded(item.fileURL)
        }
        if let ids = activeConversationIDs {
            let key = BridgeClient.conversationKey(agentID: ids.agentID, channelID: ids.channelID)
            if pendingAttachments.isEmpty {
                attachmentsByConversation.removeValue(forKey: key)
            } else {
                attachmentsByConversation[key] = pendingAttachments
            }
            let draftSnapshot = draft
            let remaining = pendingAttachments
            Task {
                await invalidatePendingRetryIfPayloadChanged(
                    agentID: ids.agentID,
                    channelID: ids.channelID,
                    draftText: draftSnapshot,
                    attachments: remaining
                )
            }
        }
    }

    func takeAttachmentTarget() -> ConversationTarget? {
        defer { attachmentTargetConversation = nil }
        return attachmentTargetConversation ?? currentConversationTarget
    }

    func addAttachment(_ payload: BridgeAttachmentPayload, to target: ConversationTarget) {
        var bucket = attachmentsByConversation[target.key]
            ?? (currentConversationKey == target.key ? pendingAttachments : [])
        bucket.append(payload)
        attachmentsByConversation[target.key] = bucket
        if currentConversationKey == target.key {
            pendingAttachments = bucket
        }
    }

    func attachmentReadFailed(for target: ConversationTarget) {
        if currentConversationKey == target.key {
            notice = "chatAttachmentReadFailed"
        }
    }

    func finishAttaching(to target: ConversationTarget) async {
        let targetDraft = currentConversationKey == target.key
            ? draft
            : await client.draft(agentID: target.agentID, channelID: target.channelID)
        await invalidatePendingRetryIfPayloadChanged(
            agentID: target.agentID,
            channelID: target.channelID,
            draftText: targetDraft,
            attachments: attachmentsByConversation[target.key] ?? []
        )
    }

    func invalidatePendingRetryIfPayloadChanged(
        agentID: String,
        channelID: String?,
        draftText: String,
        attachments: [BridgeAttachmentPayload]
    ) async {
        let key = BridgeClient.conversationKey(agentID: agentID, channelID: channelID)
        guard let existing = cachedSnapshot.pendingRetriesByConversation[key] else { return }
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let digests = attachments.map(\.fingerprint)
        if existing.text != trimmed || existing.attachmentDigests != digests {
            await client.setPendingRetry(nil, agentID: agentID, channelID: channelID)
        }
    }

    nonisolated static func removeStagedFileIfNeeded(_ url: URL?) {
        guard let url else { return }
        let stagedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileDeskAttachments", isDirectory: true)
            .standardizedFileURL.path
        if url.standardizedFileURL.path.hasPrefix(stagedRoot) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
