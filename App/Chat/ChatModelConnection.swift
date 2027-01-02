import SwiftUI

extension ChatModel {
    func beginPairing() {
        onEvent(.endEditing)
        working = true
        pairingError = false
        notice = nil
        work?.cancel()
        work = Task {
            defer { working = false }
            do {
                pairing = try await client.startPairing(bridgeURL: bridgeAddress)
                onEvent(.sent)
            } catch BridgeError.invalidURL {
                fail("bridgeInvalidAddress")
            } catch BridgeError.rateLimited {
                fail("bridgeRateLimited")
            } catch where Conversation.isCancellation(error) {
            } catch {
                fail("bridgeServerUnreachable")
            }
        }
    }

    func checkStatus(_ active: BridgePairing) {
        working = true
        pairingError = false
        notice = nil
        work?.cancel()
        work = Task {
            defer { working = false }
            do {
                let updated = try await client.checkPairingStatus(
                    bridgeURL: bridgeAddress,
                    pairingID: active.pairingID,
                    displayCode: active.displayCode
                )
                pairing = updated
                if updated.approved {
                    onEvent(.sent)
                } else {
                    notice = "pairingStillPending"
                }
            } catch BridgeError.notFound {
                pairing = nil
                fail("pairingEnded")
            } catch where Conversation.isCancellation(error) {
            } catch {
                fail("pairingUnavailable")
            }
        }
    }

    func redeem(_ active: BridgePairing) {
        working = true
        pairingError = false
        notice = nil
        work?.cancel()
        work = Task {
            defer { working = false }
            do {
                let grant = try await client.redeemPairing(bridgeURL: bridgeAddress, pairingID: active.pairingID)
                pairing = nil
                onEvent(.refreshUpdates)
                if let agent = grant.agents.first {
                    select(agentID: agent.id, channelID: agent.channels.first?.id)
                    try await conversation.loadNewest(for: self)
                    guard !Task.isCancelled else { return }
                    scroll.isNearBottom = true
                    scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: false)
                    markLatestAssistantReadIfNeeded()
                }
                conversations.offlineCache = false
                onEvent(.sent)
            } catch BridgeError.pairingPending {
                notice = "pairingStillPending"
            } catch BridgeError.notFound {
                pairing = nil
                fail("pairingEnded")
            } catch {
                fail("redemptionUnconfirmed")
            }
        }
    }

    func cancel(_ active: BridgePairing) {
        working = true
        pairingError = false
        notice = nil
        work?.cancel()
        work = Task {
            defer { working = false }
            do {
                try await client.cancelPairing(bridgeURL: bridgeAddress, pairingID: active.pairingID)
                pairing = nil
                notice = "pairingCancelled"
                onEvent(.sent)
            } catch {
                pairing = nil
                fail("cancellationUnconfirmed")
            }
        }
    }

    private func fail(_ message: LocalizedStringKey, everywhere: Bool = false) {
        pairingError = true
        notice = message
        if everywhere { conversations.notice = message }
        if !Task.isCancelled { onEvent(.sendFailed) }
    }

    func disconnectBridge() {
        guard !isDemo else { return }
        working = true
        pairingError = false
        scroll.resetGeometry()
        notice = nil
        onEvent(.stopVoice)
        cancelWork()
        conversations.stopWaiting()
        work = Task {
            defer { working = false }
            do {
                try await client.revokeGrant()
                await clearLocalState(clearStore: false)
                conversations.notice = "deviceRevoked"
                onEvent(.sent)
            } catch BridgeError.serverRejected(status: 502, message: "partial_revoke") {
                await clearLocalState(clearStore: false)
                fail("bridgePartialRevoke", everywhere: true)
            } catch BridgeError.serviceUnavailable {
                fail("bridgeRevokeUnavailable")
            } catch where Conversation.isCancellation(error) {
            } catch {
                await clearLocalState(clearStore: true)
                fail("revokeFailed", everywhere: true)
            }
        }
    }
}
