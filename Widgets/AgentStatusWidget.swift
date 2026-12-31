#if os(iOS) && canImport(WidgetKit)
import SwiftUI
import WidgetKit

@available(iOS 17.0, *)
struct AgentStatusEntry: TimelineEntry {
    let date: Date
    let snapshot: SharedAgentStatusSnapshot?

    var readySnapshot: SharedAgentStatusSnapshot? {
        guard let snapshot, !snapshot.agents.isEmpty else { return nil }
        return snapshot
    }
}

@available(iOS 17.0, *)
struct AgentStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> AgentStatusEntry {
        AgentStatusEntry(date: .now, snapshot: Self.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (AgentStatusEntry) -> Void) {
        let stored = SharedWidgetStore.live().loadSnapshot()
        completion(AgentStatusEntry(date: .now, snapshot: context.isPreview ? stored ?? Self.sample : stored))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AgentStatusEntry>) -> Void) {
        let now = Date()
        let snapshot = SharedWidgetStore.live().loadSnapshot()
        var entries = [AgentStatusEntry(date: now, snapshot: snapshot)]
        if let snapshot, snapshot.staleDate > now {
            entries.append(AgentStatusEntry(date: snapshot.staleDate, snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .never))
    }

    private static var sample: SharedAgentStatusSnapshot {
        let agent = SharedAgentEntry(id: "sample", name: "Agent", channelID: nil)
        return SharedAgentStatusSnapshot(
            grantVersion: "sample",
            agents: [agent],
            unreadCount: 3,
            pendingDecisionCount: 1,
            workingCount: 1,
            updatedAt: .now,
            items: [
                SharedStatusItem(id: "1", agentID: agent.id, channelID: nil, agentName: agent.name,
                                 title: String(localized: "widgetSampleQuestion"), state: .waiting),
                SharedStatusItem(id: "2", agentID: agent.id, channelID: nil, agentName: agent.name,
                                 title: "", state: .working)
            ]
        )
    }
}

@available(iOS 17.0, *)
struct AgentStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MobileDeskAgentStatus", provider: AgentStatusProvider()) { entry in
            AgentStatusWidgetView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("widgetStatusName")
        .description("widgetStatusDescription")
        .supportedFamilies([
            .systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline
        ])
    }
}

@available(iOS 17.0, *)
private struct AgentStatusWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: AgentStatusEntry

    var body: some View {
        content.widgetURL(destination)
    }

    private var destination: URL {
        guard let snapshot = entry.readySnapshot, snapshot.pendingDecisionCount == 0,
              let item = snapshot.topItems.first else { return SharedWidgetLink.catchUp.url }
        return item.link
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryCircular:
            circular
        case .accessoryRectangular:
            rectangular
        case .accessoryInline:
            inline
        case .systemMedium:
            if let snapshot = entry.readySnapshot {
                HStack(alignment: .top, spacing: 16) {
                    StatusSummaryColumn(snapshot: snapshot, date: entry.date, showsTopItem: false)
                        .frame(maxWidth: 116, alignment: .leading)
                    StatusItemList(snapshot: snapshot)
                }
            } else {
                emptyState
            }
        default:
            if let snapshot = entry.readySnapshot {
                StatusSummaryColumn(snapshot: snapshot, date: entry.date, showsTopItem: true)
            } else {
                emptyState
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "desktopcomputer")
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("widgetEmpty")
                .font(.subheadline)
                .foregroundStyle(.primary)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.caption)
                    .accessibilityHidden(true)
                if let snapshot = entry.readySnapshot {
                    Text(snapshot.pendingDecisionCount, format: .number)
                        .font(.title2.weight(.semibold))
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .accessibilityLabel(Text("widgetPendingCount \(snapshot.pendingDecisionCount)"))
                } else {
                    Text(verbatim: "–")
                        .font(.title2)
                        .accessibilityLabel(Text("widgetEmpty"))
                }
            }
        }
    }

    @ViewBuilder
    private var rectangular: some View {
        if let snapshot = entry.readySnapshot {
            VStack(alignment: .leading, spacing: 1) {
                Text("widgetPendingCount \(snapshot.pendingDecisionCount)")
                    .font(.headline)
                    .widgetAccentable()
                    .lineLimit(1)
                if let item = snapshot.topItems.first {
                    VStack(alignment: .leading, spacing: 1) {
                        item.stateText.lineLimit(1)
                        if !item.title.isEmpty {
                            Text(verbatim: item.title)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .privacySensitive()
                } else {
                    Text("widgetNothingActive").foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            Text("widgetEmpty")
                .font(.caption)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var inline: some View {
        if let snapshot = entry.readySnapshot {
            Label {
                Text("widgetInline \(snapshot.pendingDecisionCount) \(snapshot.workingCount)")
            } icon: {
                Image(systemName: "questionmark.bubble.fill")
            }
        } else {
            Text("widgetInlineEmpty")
        }
    }
}

@available(iOS 17.0, *)
private struct StatusSummaryColumn: View {
    let snapshot: SharedAgentStatusSnapshot
    let date: Date
    let showsTopItem: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("widgetPendingTitle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityHidden(true)
            Text(snapshot.pendingDecisionCount, format: .number)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(snapshot.pendingDecisionCount > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .widgetAccentable()
                .accessibilityLabel(Text("widgetPendingCount \(snapshot.pendingDecisionCount)"))
            Spacer(minLength: 0)
            if showsTopItem, let item = snapshot.topItems.first {
                item.stateText
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .privacySensitive()
            } else {
                Text("widgetCounts \(snapshot.workingCount) \(snapshot.unreadCount)")
                    .font(.caption)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
            Group {
                if snapshot.isStale(at: date) {
                    Label {
                        Text("widgetStale \(snapshot.updatedLabel(at: date))")
                    } icon: {
                        Image(systemName: "clock.badge.exclamationmark")
                    }
                } else {
                    Text("widgetUpdated \(snapshot.updatedLabel(at: date))")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

@available(iOS 17.0, *)
private struct StatusItemList: View {
    let snapshot: SharedAgentStatusSnapshot

    var body: some View {
        if snapshot.topItems.isEmpty {
            Text("widgetNothingActive")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            ViewThatFits(in: .vertical) {
                ForEach((1...snapshot.topItems.count).reversed(), id: \.self) { count in
                    rows(snapshot.topItems.prefix(count))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func rows(_ items: ArraySlice<SharedStatusItem>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                Link(destination: item.link) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: item.state.symbolName)
                            .font(.caption)
                            .foregroundStyle(item.state.tint)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            item.stateText
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            if !item.title.isEmpty {
                                Text(verbatim: item.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .privacySensitive()
                .accessibilityElement(children: .combine)
            }
        }
    }
}

@available(iOS 17.0, *)
private extension SharedStatusItem {
    var link: URL {
        SharedWidgetLink.agent(id: agentID, channelID: channelID).url
    }

    var stateText: Text {
        switch state {
        case .waiting: Text("widgetStateWaiting \(agentName)")
        case .working: Text("widgetStateWorking \(agentName)")
        case .stalled: Text("widgetStateStalled \(agentName)")
        case .failed: Text("widgetStateFailed \(agentName)")
        }
    }
}

@available(iOS 17.0, *)
private extension SharedAgentState {
    var symbolName: String {
        switch self {
        case .waiting: "questionmark.bubble.fill"
        case .working: "ellipsis.circle.fill"
        case .stalled: "pause.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .waiting: .accentColor
        case .working: .green
        case .stalled: .orange
        case .failed: .red
        }
    }
}
#endif
