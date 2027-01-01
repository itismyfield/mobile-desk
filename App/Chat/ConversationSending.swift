import SwiftUI

struct ModelChoice: Equatable {
    let model: String?
    let previousModel: String?
    let previousModelKnown: Bool
}

extension Conversation {
    func send(from screen: ChatModel) {
        guard !sending, !stoppingReply, !startingNewConversation else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentsToSend = attachments
        guard !text.isEmpty || !attachmentsToSend.isEmpty else { return }

        screen.onEvent(.endEditing)
        screen.onEvent(.stopVoice)
        sending = true
        notice = nil

        let grant = conversations.grantVersion
        let endedBefore = endedTurns

        sendTask = Task { [weak screen] in
            defer { sending = false }
            let existingRetry = await client.pendingRetry(agentID: agentID, channelID: channelID)
            let retryRecord = BridgeClient.resolveRetryOriginID(
                existing: existingRetry,
                text: text,
                attachments: attachmentsToSend
            )
            await client.setPendingRetry(retryRecord, agentID: agentID, channelID: channelID)

            let receipt: BridgeSendReceipt
            do {
                receipt = try await deliver(text, originID: retryRecord.originID, attachments: attachmentsToSend)
            } catch where Self.isCancellation(error) {
                return
            } catch {
                screen?.onEvent(.sendFailed)
                await explainFailedSend(error, grant: grant)
                return
            }

            screen?.onEvent(.sent)
            let sentIDs = Set(attachmentsToSend.map(\.id))
            attachments.removeAll { sentIDs.contains($0.id) }
            draft = BridgeClient.draftAfterSending(text, from: draft)
            for item in attachmentsToSend {
                Self.removeStagedFileIfNeeded(item.fileURL)
            }
            await client.updateDraft(agentID: agentID, channelID: channelID) {
                BridgeClient.draftAfterSending(text, from: $0)
            }
            await client.setPendingRetry(nil, agentID: agentID, channelID: channelID)

            await showSent(receipt, grant: grant, endedBefore: endedBefore, from: screen)
        }
    }

    func send(_ text: String, originID: String) async throws {
        if !isShown { try? await loadNewest(for: nil) }
        let grant = conversations.grantVersion
        let endedBefore = endedTurns
        let receipt = try await deliver(text, originID: originID)
        await showSent(receipt, grant: grant, endedBefore: endedBefore)
    }

    private func deliver(
        _ text: String, originID: String, attachments: [BridgeAttachmentPayload] = []
    ) async throws -> BridgeSendReceipt {
        let receipt = try await client.sendMessage(
            agentID: agentID,
            text: text,
            originID: originID,
            channelID: channelID,
            attachments: attachments,
            awaitingReplyAfter: Set(messages.filter { $0.role == "assistant" }.map(\.id))
        )
        conversations.offlineCache = false
        return receipt
    }

    private func showSent(
        _ receipt: BridgeSendReceipt, grant: String?, endedBefore: Int, from screen: ChatModel? = nil
    ) async {
        guard !Task.isCancelled, grant != nil, conversations.grantVersion == grant, endedTurns == endedBefore else {
            await client.removePendingTurns(originIDs: [receipt.originID])
            return
        }
        messages = withPendingMessages(messages)
        for shown in screens {
            shown.messageSent(fromHere: shown === screen)
        }
        waitForReply()
    }

    private func explainFailedSend(_ error: Error, grant: String?) async {
        switch error as? BridgeError {
        case .unauthorized:
            await conversations.deny(since: grant)
        case .forbidden, .notFound:
            lose()
        case .payloadTooLarge:
            notice = "chatAttachmentPayloadTooLarge"
        case .invalidInput:
            notice = "bridgeSendInvalid"
        case .conflict:
            notice = "bridgeSendConflict"
        case .rateLimited:
            notice = "bridgeRateLimited"
        case .timedOut, .deliveryUnknown:
            notice = "bridgeSendUnconfirmed"
        default:
            if Self.isTransportOffline(error) {
                conversations.offlineCache = true
            }
            notice = "bridgeSendFailed"
        }
    }

    func waitForReply() {
        replyWait?.cancel()
        replyWait = nil
        awaitedTurn = nil
        let pending = pendingTurns.last
        waitingForReply = pending != nil
        guard let pending, isShown else { return }
        awaitedTurn = pending
        let grant = conversations.grantVersion
        replyWait = Task {
            defer {
                if !Task.isCancelled {
                    waitingForReply = false
                    awaitedTurn = nil
                }
            }
            let signal = await waitForTaskFinishedSignal(turnID: pending.turnID)
            if Task.isCancelled { return }
            switch signal {
            case .unauthorized:
                await conversations.deny(since: grant)
                return
            case .inaccessible:
                lose()
                return
            case .finished, .fallbackPolling:
                break
            }

            for attempt in 0..<30 {
                if attempt > 0 {
                    try? await Task.sleep(for: conversations.replyPollInterval)
                    if Task.isCancelled { return }
                }
                do {
                    let page = try await newestPage()
                    conversations.offlineCache = false
                    if let page {
                        show(page)
                        if pending.reply(in: page.messages) != nil {
                            notice = nil
                            return
                        }
                    }
                    guard pendingTurns.contains(pending) else { return }
                } catch BridgeError.unauthorized {
                    await conversations.deny(since: grant)
                    return
                } catch BridgeError.forbidden, BridgeError.notFound {
                    lose()
                    return
                } catch where Self.isCancellation(error) {
                    return
                } catch {
                    if Self.isTransportOffline(error) {
                        conversations.offlineCache = true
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

    private func waitForTaskFinishedSignal(turnID: String?) async -> ReplySignalOutcome {
        do {
            let (status, bytes) = try await client.openTaskEventStream(
                inCall: false,
                watchAgentID: agentID,
                watchChannelID: channelID,
                watchTurnID: turnID
            )
            switch status {
            case 401: return .unauthorized
            case 403: return .inaccessible
            case 200:
                var decoder = BridgeTaskEventLineDecoder()
                var parser = BridgeTaskEventSSEParser()
                for try await byte in bytes {
                    if Task.isCancelled { return .fallbackPolling }
                    if let line = decoder.append(byte),
                       let event = parser.feedLine(line),
                       Self.matchesTurnFinished(event, agentID: agentID, channelID: channelID, turnID: turnID) {
                        return .finished
                    }
                }
                let trailing = decoder.flush().flatMap { parser.feedLine($0) }
                let ended = [trailing, parser.finish()].compactMap { $0 }.contains {
                    Self.matchesTurnFinished($0, agentID: agentID, channelID: channelID, turnID: turnID)
                }
                return ended ? .finished : .fallbackPolling
            default: return .fallbackPolling
            }
        } catch BridgeError.unauthorized {
            return .unauthorized
        } catch BridgeError.forbidden {
            return .inaccessible
        } catch {
            return .fallbackPolling
        }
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

    func refreshSettings() {
        guard !conversations.isDemo else { return }
        let grant = conversations.grantVersion
        settingsWork?.cancel()
        settingsWork = Task {
            do {
                let fetched = try await client.fetchConversationSettings(agentID: agentID, channelID: channelID)
                guard !Task.isCancelled else { return }
                settings = applyingModelChoice(to: fetched)
            } catch BridgeError.unauthorized {
                guard !Task.isCancelled else { return }
                await conversations.deny(since: grant)
            } catch {
                return
            }
        }
    }

    private func applyingModelChoice(to fetched: BridgeConversationSettings) -> BridgeConversationSettings {
        guard let choice = modelChoice else { return fetched }
        guard !choice.previousModelKnown || fetched.model == choice.model || fetched.model == choice.previousModel else {
            modelChoice = nil
            return fetched
        }
        modelChoice = ModelChoice(model: choice.model, previousModel: fetched.model, previousModelKnown: true)
        return fetched.replacing(model: choice.model, activeTurn: fetched.activeTurn)
    }

    func stopReply(from screen: ChatModel) async -> Bool {
        if conversations.isDemo {
            waitingForReply = false
            settings = settings?.withoutActiveTurn
            notice = "chatStopReplySucceeded"
            screen.onEvent(.sent)
            return true
        }
        guard !stoppingReply else { return false }
        let grant = conversations.grantVersion
        stoppingReply = true
        defer { stoppingReply = false }
        do {
            let result = try await stopReply()
            screen.onEvent(.sent)
            await refresh(
                for: screen,
                thenSay: result.stopped ? "chatStopReplySucceeded" : "chatStopReplyAlreadyIdle"
            )
            return true
        } catch {
            await explainFailedControl(error, from: screen, grant: grant, notice: "chatStopReplyFailed")
            return false
        }
    }

    func stopReply() async throws -> BridgeStopReplyResult {
        let grant = conversations.grantVersion
        let originsToStop = Set(pendingTurns.map(\.originID))
        let result = try await client.stopAgentReply(agentID: agentID, channelID: channelID)
        guard conversations.grantVersion == grant else { throw BridgeError.notPaired }
        await endTurns(originsToStop)
        return result
    }

    func startOver(from screen: ChatModel) async -> Bool {
        if conversations.isDemo {
            waitingForReply = false
            notice = "chatNewConversationStarted"
            screen.onEvent(.sent)
            return true
        }
        guard !startingNewConversation else { return false }
        let grant = conversations.grantVersion
        let originsToClear = Set(pendingTurns.map(\.originID))
        startingNewConversation = true
        defer { startingNewConversation = false }
        do {
            let result = try await client.startNewConversation(agentID: agentID, channelID: channelID)
            guard conversations.grantVersion == grant else { return false }
            screen.onEvent(result.cleared ? .sent : .sendFailed)
            guard result.cleared else {
                notice = "chatNewConversationFailed"
                return false
            }
            await endTurns(originsToClear)
            await refresh(for: screen, keepsPosition: false, thenSay: "chatNewConversationStarted")
            return true
        } catch {
            await explainFailedControl(error, from: screen, grant: grant, notice: "chatNewConversationFailed")
            return false
        }
    }

    private func endTurns(_ origins: Set<String>) async {
        endedTurns += 1
        await client.removePendingTurns(originIDs: origins)
        if pendingTurns.isEmpty { stopWaiting() }
        if settings?.activeTurn == true { settings = settings?.withoutActiveTurn }
    }

    private func refresh(for screen: ChatModel, keepsPosition: Bool = true, thenSay outcome: LocalizedStringKey) async {
        guard isShown else { return }
        await refresh(for: screen, keepsPosition: keepsPosition)
        if !isClosed, notice == nil { notice = outcome }
    }

    private func explainFailedControl(
        _ error: Error, from screen: ChatModel, grant: String?, notice failure: LocalizedStringKey
    ) async {
        guard !Self.isCancellation(error) else { return }
        switch error as? BridgeError {
        case .unauthorized:
            screen.onEvent(.sendFailed)
            await conversations.deny(since: grant)
        case _ where conversations.grantVersion != grant:
            return
        case .forbidden, .notFound:
            screen.onEvent(.sendFailed)
            lose()
        default:
            screen.onEvent(.sendFailed)
            if Self.isTransportOffline(error) {
                conversations.offlineCache = true
            }
            notice = failure
        }
    }

    func changeModel(to selector: String, from screen: ChatModel) async -> Bool {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if conversations.isDemo {
            let effective = trimmed.caseInsensitiveCompare("default") == .orderedSame ? nil : trimmed
            settings = BridgeConversationSettings(
                agentID: agentID,
                channelID: channelID,
                provider: settings?.provider ?? "claude",
                model: effective,
                availableModels: availableModels(including: effective),
                activeTurn: settings?.activeTurn ?? false
            )
            notice = "chatModelChangedApplied"
            screen.onEvent(.sent)
            return true
        }
        guard !changingModel else { return false }
        let grant = conversations.grantVersion
        settingsWork?.cancel()
        settingsWork = nil
        changingModel = true
        defer { changingModel = false }
        do {
            let result = try await client.changeConversationModel(agentID: agentID, channelID: channelID, model: trimmed)
            guard conversations.grantVersion == grant else { return false }
            screen.onEvent(.sent)
            settingsWork?.cancel()
            settingsWork = nil
            let earlierChoice = modelChoice
            modelChoice = ModelChoice(
                model: result.model,
                previousModel: earlierChoice.map(\.previousModel) ?? settings?.model,
                previousModelKnown: earlierChoice?.previousModelKnown ?? (settings != nil)
            )
            settings = BridgeConversationSettings(
                agentID: agentID,
                channelID: result.channelID ?? channelID,
                provider: result.provider,
                model: result.model,
                availableModels: availableModels(including: result.model),
                activeTurn: settings?.activeTurn ?? false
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
        } catch {
            await explainFailedControl(error, from: screen, grant: grant, notice: "chatModelChangeFailed")
            return false
        }
    }

    private func availableModels(including model: String?) -> [String] {
        guard let model, !model.isEmpty,
              !availableModels.contains(where: { $0.caseInsensitiveCompare(model) == .orderedSame }) else { return availableModels }
        return availableModels + [model]
    }
}
