import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct MobileDeskWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgentStatusWidget()
        ControlLiveActivityWidget()
        CallToggleControlWidget()
    }
}

struct ControlLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ControlActivityAttributes.self) { context in
            let agent = context.state.source.controlAgent
            let title = agent?.name ?? context.state.source.displayTitle
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(title, systemImage: context.state.source.symbolName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(context.state.goalText)
                        .font(.headline)
                        .lineLimit(3)
                        .accessibilityLabel(context.state.goalText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                StopControlButton(turn: context.state.source.stopTarget(turn: agent?.turn))
            }
            .padding()
            .activityBackgroundTint(Color(uiColor: .systemBackground))
            .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            let needsAnswer = context.state.urgency == .needsAnswer
            let agent = context.state.source.controlAgent
            let title = agent?.name ?? context.state.source.displayTitle
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Image(systemName: needsAnswer ? "questionmark.circle.fill" : context.state.source.symbolName)
                            .foregroundStyle(needsAnswer ? .orange : .primary)
                            .accessibilityHidden(true)
                        if needsAnswer {
                            Text("callTaskNeedsAnswer")
                                .foregroundStyle(.orange)
                        } else {
                            Text(title)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(minHeight: 44)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    StopControlButton(turn: context.state.source.stopTarget(turn: agent?.turn))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: context.state.source.symbolName)
                            .font(.subheadline.weight(.semibold))
                            .hidden()
                        Text(context.state.goalText)
                            .font(.body)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.trailing, 8)
                }
            } compactLeading: {
                Image(systemName: needsAnswer ? "questionmark.circle.fill" : context.state.source.symbolName)
                    .foregroundStyle(needsAnswer ? .orange : .green)
                    .accessibilityLabel(needsAnswer ? Text("callTaskNeedsAnswer") : Text(title))
            } compactTrailing: {
                if needsAnswer {
                    Text("callTaskNeedsAnswer")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 68)
                } else if context.state.compactGoal.isEmpty {
                    Circle().fill(.green).frame(width: 8, height: 8)
                        .accessibilityLabel("goalDefault")
                } else {
                    Text(context.state.compactGoal)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 64)
                }
            } minimal: {
                Image(systemName: needsAnswer ? "questionmark.circle.fill" : context.state.source.symbolName)
                    .foregroundStyle(needsAnswer ? .orange : .primary)
                    .accessibilityLabel(needsAnswer ? Text("callTaskNeedsAnswer") : Text(title))
            }
        }
    }
}

private extension ControlActivitySource {
    var controlAgent: SharedControlAgent? {
        self == .homeAgent ? SharedWidgetStore.live().controlAgent() : nil
    }
}

private struct StopControlButton: View {
    let turn: String?

    var body: some View {
        Button(intent: StopControlLiveActivityIntent(turn: turn)) {
            Text("goalStop")
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 15)
                .background(.red.opacity(0.18), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

struct CallToggleControlWidget: ControlWidget {
    static let kind = "MobileDeskCallToggle"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: ToggleCallIntent()) {
                Label("callControlTitle", systemImage: "phone.fill")
            }
        }
        .displayName("callControlTitle")
        .description("callControlDescription")
    }
}
