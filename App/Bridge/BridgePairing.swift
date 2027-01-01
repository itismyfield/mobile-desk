import Foundation

struct BridgePairing: Codable, Sendable, Equatable {
    let pairingID: String
    let displayCode: String
    let expiresIn: Int
    let approved: Bool
}

struct BridgeGrant: Codable, Sendable, Equatable {
    let bridgeURL: String
    let grantVersion: String
    let agents: [BridgeAgent]
    let expiresIn: Int
}

extension BridgeClient {
    func startPairing(bridgeURL: String) async throws -> BridgePairing {
        let base = try Self.normalizedBaseURL(bridgeURL)
        struct Body: Decodable {
            let pairing_id: String
            let display_code: String
            let expires_in: Int
        }
        let (data, status) = try await send(base: base, method: "POST", path: "/api/mobile/v1/pairings", grantVersion: nil, jsonBody: nil)
        guard status == 201, let decoded = try? JSONDecoder().decode(Body.self, from: data) else {
            throw mapFailure(status: status, data: data)
        }
        try? await store.update { state in
            guard state.grantVersion == nil else { return }
            state.conversationsBridgeURL = state.conversationsBridgeURL ?? state.bridgeURL
            state.bridgeURL = base.absoluteString
        }
        return BridgePairing(
            pairingID: decoded.pairing_id,
            displayCode: decoded.display_code,
            expiresIn: decoded.expires_in,
            approved: false
        )
    }

    func checkPairingStatus(bridgeURL: String, pairingID: String, displayCode: String) async throws -> BridgePairing {
        let base = try Self.normalizedBaseURL(bridgeURL)
        struct Body: Decodable {
            let pairing_id: String
            let state: String
            let expires_in: Int
        }
        let (data, status) = try await send(
            base: base, method: "GET", path: "/api/mobile/v1/pairings/\(pairingID)",
            grantVersion: nil, jsonBody: nil, retryOnServiceUnavailable: false
        )
        guard (status == 200 || status == 202), let decoded = try? JSONDecoder().decode(Body.self, from: data) else {
            throw mapFailure(status: status, data: data)
        }
        return BridgePairing(
            pairingID: decoded.pairing_id,
            displayCode: displayCode,
            expiresIn: decoded.expires_in,
            approved: decoded.state == "approved" && status == 200
        )
    }

    func cancelPairing(bridgeURL: String, pairingID: String) async throws {
        let base = try Self.normalizedBaseURL(bridgeURL)
        let (data, status) = try await send(
            base: base, method: "DELETE", path: "/api/mobile/v1/pairings/\(pairingID)",
            grantVersion: nil, jsonBody: nil, retryOnServiceUnavailable: false
        )
        guard status == 200 else {
            throw mapFailure(status: status, data: data)
        }
    }

    func redeemPairing(bridgeURL: String, pairingID: String) async throws -> BridgeGrant {
        let base = try Self.normalizedBaseURL(bridgeURL)
        let (data, status) = try await send(base: base, method: "POST", path: "/api/mobile/v1/pairings/\(pairingID)/redeem", grantVersion: nil, jsonBody: nil)
        guard status == 200 else {
            throw mapFailure(status: status, data: data)
        }
        let grant = try decodeGrant(data: data, bridgeURL: base.absoluteString)
        try await store.update { state in
            state.openConversations(of: grant.bridgeURL)
            state.bridgeURL = grant.bridgeURL
            state.grantVersion = grant.grantVersion
            state.agents = grant.agents
            Self.pruneInaccessibleState(&state)
            if state.selectedAgentID == nil || !grant.agents.contains(where: { $0.id == state.selectedAgentID }) {
                state.selectedAgentID = grant.agents.first?.id
                state.selectedChannelID = grant.agents.first?.channels.first?.id
            } else if let selected = grant.agents.first(where: { $0.id == state.selectedAgentID }),
                      state.selectedChannelID == nil {
                state.selectedChannelID = selected.channels.first?.id
            }
        }
        await agentsFreshness.record(base: base, grantVersion: grant.grantVersion, at: now())
        return grant
    }

    func clearLocalSession() async {
        try? await store.clearGrant()
    }

    func revokeGrant() async throws {
        let granted = try? await requireGrant()
        var remoteError: Error?
        if let (base, grantVersion) = granted {
            do {
                let (data, status) = try await send(
                    base: base,
                    method: "DELETE",
                    path: "/api/mobile/v1/grant",
                    grantVersion: grantVersion,
                    jsonBody: nil,
                    retryOnServiceUnavailable: false
                )
                if status != 200 {
                    remoteError = mapFailure(status: status, data: data)
                }
            } catch BridgeError.serviceUnavailable {
                throw BridgeError.serviceUnavailable
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw error
            } catch {
                remoteError = error
            }
        }
        try? await store.clearGrant()
        try? keyStore.resetKey()
        if let remoteError {
            throw remoteError
        }
    }

    func decodeGrant(data: Data, bridgeURL: String) throws -> BridgeGrant {
        struct RawGrant: Decodable {
            let agents: [String]
            let agent_details: [BridgeAgent]?
            let grant_version: String
            let expires_in: Int
        }
        guard let decoded = try? JSONDecoder().decode(RawGrant.self, from: data) else {
            throw BridgeError.invalidResponse
        }
        let resolvedAgents: [BridgeAgent]
        if let details = decoded.agent_details, !details.isEmpty {
            resolvedAgents = details
        } else {
            resolvedAgents = decoded.agents.map { BridgeAgent(id: $0, name: $0) }
        }
        return BridgeGrant(
            bridgeURL: bridgeURL,
            grantVersion: decoded.grant_version,
            agents: resolvedAgents,
            expiresIn: decoded.expires_in
        )
    }
}
