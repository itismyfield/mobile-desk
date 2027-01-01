import SwiftUI

enum AgentPickerMetrics {
    @MainActor
    static func relativeTimestamp(_ date: Date, locale: Locale, now: Date = Date()) -> String {
        let interval = now.timeIntervalSince(date)
        if abs(interval) < 60 {
            return String(localized: "chatTimeJustNow", locale: locale)
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func taskStatus(
        for agent: BridgeAgent,
        activeTurnAgentID: String?,
        in snapshot: BridgeCacheSnapshot
    ) -> AgentTaskStatus? {
        if activeTurnAgentID == agent.id {
            return .inProgress
        }
        guard let items = snapshot.catchUp?.items else { return nil }
        let matching = items.filter { $0.agentID == agent.id }
        if matching.contains(where: { $0.kind == .needsReply }) {
            return .needsReply
        }
        if matching.contains(where: { $0.kind == .failed }) {
            return .failed
        }
        if matching.contains(where: { $0.kind == .stalled }) { return .stalled }
        if matching.contains(where: { $0.kind == .completed }) {
            return .completed
        }
        return nil
    }

    static func sortedEntries(
        _ agents: [BridgeAgent],
        snapshot: BridgeCacheSnapshot,
        locale: Locale
    ) -> [AgentPickerEntry] {
        agents.map { agent in
            let latest = snapshot.latestMessage(for: agent.id)
            return AgentPickerEntry(
                agent: agent,
                latest: latest,
                latestDate: latest.flatMap { BridgeTimestamp.date($0.createdAt) }
            )
        }
        .sorted { lhs, rhs in
            switch (lhs.latestDate, rhs.latestDate) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                let titleOrder = lhs.agent.title(locale).localizedStandardCompare(rhs.agent.title(locale))
                if titleOrder != .orderedSame {
                    return titleOrder == .orderedAscending
                }
                return lhs.id < rhs.id
            }
        }
    }
}

struct AgentPickerEntry: Identifiable {
    let agent: BridgeAgent
    let latest: BridgeMessage?
    let latestDate: Date?

    var id: String { agent.id }
}

struct AgentPickerSheet: View {
    private let entries: [AgentPickerEntry]
    let currentAgentID: String?
    let currentChannelID: String?
    let snapshot: BridgeCacheSnapshot
    let activeTurnAgentID: String?
    let locale: Locale
    let onSelect: (BridgeAgent, BridgeAgentChannel?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""

    init(
        agents: [BridgeAgent],
        currentAgentID: String?,
        currentChannelID: String?,
        snapshot: BridgeCacheSnapshot,
        activeTurnAgentID: String?,
        locale: Locale,
        onSelect: @escaping (BridgeAgent, BridgeAgentChannel?) -> Void
    ) {
        self.entries = AgentPickerMetrics.sortedEntries(agents, snapshot: snapshot, locale: locale)
        self.currentAgentID = currentAgentID
        self.currentChannelID = currentChannelID
        self.snapshot = snapshot
        self.activeTurnAgentID = activeTurnAgentID
        self.locale = locale
        self.onSelect = onSelect
    }

    var body: some View {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleEntries = trimmedQuery.isEmpty ? entries : entries.filter { $0.agent.matches(trimmedQuery) }
        NavigationStack {
            List {
                ForEach(visibleEntries) { entry in
                    let agent = entry.agent
                    AgentPickerRow(
                        entry: entry,
                        isSelectedAgent: currentAgentID == agent.id,
                        currentChannelID: currentAgentID == agent.id ? currentChannelID : nil,
                        snapshot: snapshot,
                        activeTurnAgentID: activeTurnAgentID,
                        locale: locale,
                        reduceMotion: reduceMotion
                    ) { chosenChannel in
                        AppHaptics.shared.gestureModeChanged()
                        onSelect(agent, chosenChannel)
                        dismiss()
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if visibleEntries.isEmpty {
                    ContentUnavailableView {
                        Label(
                            trimmedQuery.isEmpty ? "noAgents" : "chatPickerNoSearchResults",
                            systemImage: "person.crop.circle.badge.questionmark"
                        )
                    }
                }
            }
            .searchable(text: $query, prompt: "searchAgents")
            .navigationTitle("agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                        .tint(.primary)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }
}

private struct AgentPickerRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let entry: AgentPickerEntry
    let isSelectedAgent: Bool
    let currentChannelID: String?
    let snapshot: BridgeCacheSnapshot
    let activeTurnAgentID: String?
    let locale: Locale
    let reduceMotion: Bool
    let onChoose: (BridgeAgentChannel?) -> Void

    private var agent: BridgeAgent { entry.agent }

    private var status: AgentTaskStatus? {
        AgentPickerMetrics.taskStatus(for: agent, activeTurnAgentID: activeTurnAgentID, in: snapshot)
    }

    private var unread: Bool {
        snapshot.hasAnyUnread(for: agent)
    }

    private var previewText: String {
        guard let latest = entry.latest else {
            return String(localized: "bridgeNoMessages", locale: locale)
        }
        let trimmed = latest.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty else { return trimmed }
        return String(
            format: String(localized: "chatAttachmentCountFormat", locale: locale),
            latest.attachments.count
        )
    }

    private var defaultChannelForTap: BridgeAgentChannel? {
        if isSelectedAgent, let currentChannelID, let matched = agent.channel(for: currentChannelID) {
            return matched
        }
        return agent.channels.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                onChoose(defaultChannelForTap)
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    AgentBotAvatarView(agentID: agent.id, status: status, size: 40)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        AdaptiveAccessibilityStack(horizontalAlignment: .firstTextBaseline, horizontalSpacing: 6) {
                            Text(verbatim: agent.title(locale))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                            if let status {
                                statusBadge(status)
                            }

                            if !dynamicTypeSize.isAccessibilitySize {
                                Spacer(minLength: 4)
                            }

                            if let latestDate = entry.latestDate {
                                Text(verbatim: AgentPickerMetrics.relativeTimestamp(latestDate, locale: locale))
                                    .font(.caption)
                                    .foregroundStyle(.secondaryText)
                                    .monospacedDigit()
                            }
                        }

                        HStack(alignment: .center, spacing: 8) {
                            Text(verbatim: previewText)
                                .font(.subheadline)
                                .foregroundStyle(.secondaryText)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if isSelectedAgent {
                                Image(systemName: "checkmark")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityLabel(Text("chatSelectedAgentLabel"))
                            } else if unread {
                                Circle()
                                    .fill(Color.accentText)
                                    .frame(width: 9, height: 9)
                                    .accessibilityLabel(Text("chatUnreadRepliesLabel"))
                            }
                        }
                    }
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent.\(agent.id)")

            if agent.channels.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(agent.channels) { channel in
                            let selectedChannel = isSelectedAgent && currentChannelID == channel.id
                            let channelUnread = snapshot.hasUnread(for: agent, channelID: channel.id)
                            Button {
                                onChoose(channel)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(verbatim: channel.shortBadge)
                                        .font(.caption.monospaced().weight(.semibold))
                                    if selectedChannel {
                                        Image(systemName: "checkmark")
                                            .font(.caption2.weight(.bold))
                                    } else if channelUnread {
                                        Circle()
                                            .fill(Color.accentText)
                                            .frame(width: 6, height: 6)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(
                                            selectedChannel
                                                ? Color.accentFill
                                                : Color(uiColor: .tertiarySystemFill)
                                        )
                                )
                                .foregroundStyle(selectedChannel ? Color.white : Color.primary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("agent.\(agent.id).channel.\(channel.id)")
                            .accessibilityLabel(Text(verbatim: "\(agent.title(locale)) \(channel.name)"))
                            .accessibilityAddTraits(selectedChannel ? .isSelected : [])
                        }
                    }
                    .padding(.leading, 52)
                }
            }
        }
    }

    private func statusBadge(_ status: AgentTaskStatus) -> some View {
        let style: (LocalizedStringKey, Color) = switch status {
        case .inProgress: ("chatAgentStatusWorking", .accentText)
        case .needsReply: ("chatAgentStatusNeedsReply", .warningText)
        case .completed: ("chatAgentStatusDone", .successText)
        case .stalled: ("chatAgentStatusStalled", .warningText)
        case .failed: ("chatAgentStatusFailed", .dangerText)
        case .skipped: ("chatAgentStatusDone", .secondaryText)
        }
        return HStack(spacing: 4) {
            Circle()
                .fill(style.1)
                .frame(width: 6, height: 6)
            Text(style.0)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(style.1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(style.1.opacity(0.12), in: Capsule())
    }
}
