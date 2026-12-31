import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct MobileDeskWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgentStatusWidget()
        ControlLiveActivityWidget()
        if #available(iOS 18.0, *) {
            CallToggleControlWidget()
        }
    }
}

struct ControlLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ControlActivityAttributes.self) { context in
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(context.state.source.displayTitle, systemImage: context.state.source.symbolName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(context.state.goalText)
                        .font(.headline)
                        .lineLimit(3)
                        .accessibilityLabel(context.state.goalText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                StopControlButton()
            }
            .padding()
            .activityBackgroundTint(Color(uiColor: .systemBackground))
            .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Image(systemName: context.state.source.symbolName)
                            .accessibilityHidden(true)
                        Text(context.state.source.displayTitle)
                    }
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(minHeight: 44)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    StopControlButton()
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
                Image(systemName: context.state.source.symbolName)
                    .foregroundStyle(.green)
                    .accessibilityLabel(context.state.source.displayTitle)
            } compactTrailing: {
                if context.state.compactGoal.isEmpty {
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
                Image(systemName: context.state.source.symbolName)
                    .accessibilityLabel(context.state.source.displayTitle)
            }
        }
    }
}

private struct StopControlButton: View {
    var body: some View {
        Button(intent: StopControlLiveActivityIntent()) {
            Text("goalStop")
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 10)
                .background(.red.opacity(0.18), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

@available(iOS 18.0, *)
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
