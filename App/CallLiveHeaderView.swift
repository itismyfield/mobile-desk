import SwiftUI

@MainActor
struct CallVoiceBubble: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let active: Bool
    let speaking: Bool
    let compact: Bool

    private var containerSize: CGFloat {
        compact ? 104 : 156
    }

    private var coreDiameter: CGFloat {
        if compact {
            return active ? 62 : 56
        }
        return active ? 94 : 78
    }

    private var middleDiameter: CGFloat {
        if compact {
            return active ? 80 : 72
        }
        return active ? 122 : 100
    }

    private var outerDiameter: CGFloat {
        if compact {
            return active ? 98 : 86
        }
        return active ? 148 : 118
    }

    private var iconSize: CGFloat {
        if compact {
            return active ? 24 : 22
        }
        return active ? 34 : 28
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || !active)) { timeline in
            let wave: CGFloat = {
                guard active, !reduceMotion else { return 0 }
                let t = timeline.date.timeIntervalSinceReferenceDate
                return CGFloat((sin(t * 2.4) + 1.0) * 0.5)
            }()
            let outerScale: CGFloat = (!reduceMotion && active) ? (0.94 + 0.12 * wave) : 1.0
            let middleScale: CGFloat = (!reduceMotion && speaking) ? 1.10 : 1.0

            ZStack {
                Circle()
                    .fill(Color.accentText.opacity(active ? (0.10 + 0.08 * Double(wave)) : 0.07))
                    .frame(width: outerDiameter, height: outerDiameter)
                    .scaleEffect(outerScale)

                Circle()
                    .fill(Color.accentText.opacity(speaking ? 0.28 : (active ? 0.20 : 0.12)))
                    .frame(width: middleDiameter, height: middleDiameter)
                    .scaleEffect(middleScale)

                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.accentFill, Color.accentFill.opacity(0.76)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: coreDiameter, height: coreDiameter)
                    .overlay {
                        Image(systemName: active ? "waveform" : "phone.fill")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(.white)
                    }
            }
            .frame(width: containerSize, height: containerSize)
            .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: active)
            .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: speaking)
            .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: compact)
        }
        .accessibilityHidden(true)
    }
}

@MainActor
struct CallLiveStatusBanner: View {
    let canStop: Bool
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)

                Text("controlReadyStatus")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if canStop {
                Button(role: .destructive, action: onStop) {
                    HStack(spacing: 8) {
                        Image(systemName: "stop.circle.fill")
                            .accessibilityHidden(true)
                        Text("controlStop")
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.dangerFill)
                .controlSize(.large)
                .accessibilityIdentifier("controlStopButton")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
    }
}
