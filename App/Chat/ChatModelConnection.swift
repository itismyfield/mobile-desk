import SwiftUI

extension ChatModel {
    func beginPairing() {
        onEvent(.endEditing)
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                pairing = try await client.startPairing(bridgeURL: bridgeAddress)
            } catch BridgeError.invalidURL {
                notice = "bridgeInvalidAddress"
            } catch BridgeError.rateLimited {
                notice = "bridgeRateLimited"
            } catch {
                notice = "pairingUnavailable"
            }
        }
    }

    func checkStatus(_ active: BridgePairing) {
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                let updated = try await client.checkPairingStatus(
                    bridgeURL: bridgeAddress,
                    pairingID: active.pairingID,
                    displayCode: active.displayCode
                )
                pairing = updated
                if !updated.approved {
                    notice = "pairingStillPending"
                }
            } catch BridgeError.notFound {
                pairing = nil
                notice = "pairingEnded"
            } catch {
                notice = "pairingUnavailable"
            }
        }
    }

    func redeem(_ active: BridgePairing) {
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                let grant = try await client.redeemPairing(bridgeURL: bridgeAddress, pairingID: active.pairingID)
                pairing = nil
                grantVersion = grant.grantVersion
                onEvent(.refreshUpdates)
                agents = grant.agents
                selectedAgentID = grant.agents.first?.id
                selectedChannelID = grant.agents.first?.channels.first?.id
                let redeemToken = conversationSwitchToken
                if let agentID = selectedAgentID {
                    let initialChannelID = selectedChannelID
                    let restoredKey = BridgeClient.conversationKey(agentID: agentID, channelID: initialChannelID)
                    let snapBeforeFetch = cachedSnapshot
                    guard selectedAgentID == agentID,
                          selectedChannelID == initialChannelID,
                          conversationSwitchToken == redeemToken else { return }
                    draft = snapBeforeFetch.draftsByConversation[restoredKey] ?? ""
                    let page = try await client.fetchMessages(agentID: agentID, channelID: initialChannelID)
                    guard selectedAgentID == agentID,
                          selectedChannelID == initialChannelID,
                          conversationSwitchToken == redeemToken else { return }
                    messages = page.messages
                    nextBefore = page.nextBefore
                    scroll.isNearBottom = true
                    scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
                    markLatestAssistantReadIfNeeded()
                }
                offlineCache = false
                onEvent(.sent)
            } catch BridgeError.pairingPending {
                notice = "pairingStillPending"
            } catch BridgeError.notFound {
                pairing = nil
                notice = "pairingEnded"
            } catch {
                notice = "redemptionUnconfirmed"
            }
        }
    }

    func cancel(_ active: BridgePairing) {
        busy = true
        notice = nil
        work?.cancel()
        work = Task {
            defer { busy = false }
            do {
                try await client.cancelPairing(bridgeURL: bridgeAddress, pairingID: active.pairingID)
                pairing = nil
                notice = "pairingCancelled"
            } catch {
                pairing = nil
                notice = "cancellationUnconfirmed"
            }
        }
    }

    func disconnectBridge() {
        guard !isDemo else { return }
        busy = true
        scroll.resetGeometry()
        waitingForReply = false
        notice = nil
        onEvent(.stopVoice)
        work?.cancel()
        pollTask?.cancel()
        pollTask = nil
        scroll.stopSettling()
        olderWork?.cancel()
        work = Task {
            defer { busy = false }
            do {
                try await client.revokeGrant()
                await clearLocalState(clearStore: false)
                notice = "deviceRevoked"
            } catch BridgeError.serverRejected(status: 502, message: "partial_revoke") {
                await clearLocalState(clearStore: false)
                notice = "bridgePartialRevoke"
            } catch BridgeError.serviceUnavailable {
                notice = "bridgeRevokeUnavailable"
            } catch where Self.isCancellation(error) {
            } catch {
                await clearLocalState(clearStore: true)
                notice = "revokeFailed"
            }
        }
    }
}
