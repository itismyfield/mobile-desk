import AVFAudio
import SwiftUI

@MainActor
struct CatchUpBundleBanner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(DeskWindowState.self) private var window
    let store: CatchUpStore

    private var stackedCount: Int {
        store.engine.unseenCount + store.engine.awaitingAgentReplyCount
    }

    private var badgeIcon: String {
        if store.engine.arrivedAgentReplyCount > 0 {
            return "envelope.badge.fill"
        }
        if store.engine.summary.unansweredReplyCount > 0 {
            return "questionmark.bubble.fill"
        }
        return "tray.full.fill"
    }

    private var badgeTint: Color {
        if store.engine.arrivedAgentReplyCount > 0 {
            return .accentText
        }
        if store.engine.summary.unansweredReplyCount > 0 {
            return .warningText
        }
        return .successText
    }

    var body: some View {
        if store.engine.showsBundleBanner {
            deckButton
        } else if let message = store.bannerWarningMessage {
            Button {
                Task { await store.reload() }
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        warning(message)
                        Text("catchUpReload")
                            .font(.footnote)
                            .foregroundStyle(.secondaryText)
                    }
                    Spacer()
                    if store.isRefreshingFromBridge {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .accessibilityHidden(true)
                    }
                }
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            }
            .buttonStyle(.plain)
            .disabled(store.isRefreshingFromBridge)
            .accessibilityIdentifier("catchUpBundleErrorBanner")
        }
    }

    private func warning(_ message: String) -> some View {
        Label {
            Text(verbatim: message)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(store.loadErrorMessage == nil ? Color.warningText : Color.dangerText)
        }
        .font(.footnote.weight(.medium))
        .accessibilityIdentifier("catchUpBannerWarning")
    }

    private var deckButton: some View {
        Button {
            store.openDeck(in: window.id, reduceMotion: reduceMotion)
        } label: {
            ZStack(alignment: .bottom) {
                if stackedCount >= 3 {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.55))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color(uiColor: .separator).opacity(0.20), lineWidth: 1)
                        )
                        .frame(height: 52)
                        .padding(.horizontal, 20)
                        .offset(y: 12)
                        .accessibilityHidden(true)
                }

                if stackedCount >= 2 {
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.80))
                        .overlay(
                            RoundedRectangle(cornerRadius: 19, style: .continuous)
                                .strokeBorder(Color(uiColor: .separator).opacity(0.24), lineWidth: 1)
                        )
                        .frame(height: 56)
                        .padding(.horizontal, 10)
                        .offset(y: 6)
                        .accessibilityHidden(true)
                }

                HStack(spacing: 12) {
                    Image(systemName: badgeIcon)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(badgeTint)
                        .frame(width: 40, height: 40)
                        .background(badgeTint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: store.engine.bundleHeadline)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)

                        if !store.engine.bundleSubtitle.isEmpty {
                            Text(verbatim: store.engine.bundleSubtitle)
                                .font(.footnote)
                                .foregroundStyle(.secondaryText)
                                .multilineTextAlignment(.leading)
                        }
                        if let message = store.bannerWarningMessage {
                            warning(message)
                        }
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                .background(
                    Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color(uiColor: .separator).opacity(0.25), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.06), radius: 8, y: 3)
            }
            .padding(.bottom, stackedCount >= 3 ? 12 : (stackedCount >= 2 ? 6 : 0))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("catchUpBundleBanner")
    }
}

private struct HorizontalShakeEffect: GeometryEffect {
    var shakes: CGFloat

    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = sin(shakes * .pi * 2.0 * 3.0) * 8.0
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}

private struct ExitingCardGhost: Identifiable, Equatable {
    let id: UUID
    let card: CatchUpCard
    let action: CatchUpSwipeAction
    let startOffsetX: Double
    let startOffsetY: Double
    let fingerY: CGFloat
    let referenceWidth: Double
    let screenHeight: Double
    let beat1Duration: Double
    let beat2Duration: Double
    let beat3Duration: Double
    let startTime: TimeInterval
    var committed: Bool

    func sample(at now: TimeInterval) -> AppMotion.SwipeSample {
        let elapsed = max(0, now - startTime)
        switch action.direction {
        case .right:
            return AppMotion.SwipeChoreography.evaluateHorizontal(
                elapsed: elapsed,
                sign: 1,
                referenceWidth: referenceWidth,
                startX: startOffsetX,
                startY: startOffsetY,
                beat1Duration: beat1Duration,
                beat2Duration: beat2Duration,
                beat3Duration: beat3Duration
            )
        case .left:
            return AppMotion.SwipeChoreography.evaluateHorizontal(
                elapsed: elapsed,
                sign: -1,
                referenceWidth: referenceWidth,
                startX: startOffsetX,
                startY: startOffsetY,
                beat1Duration: beat1Duration,
                beat2Duration: beat2Duration,
                beat3Duration: beat3Duration
            )
        case .up:
            return AppMotion.SwipeChoreography.evaluateVerticalUp(
                elapsed: elapsed,
                startX: startOffsetX,
                startY: startOffsetY,
                beat1Duration: beat1Duration,
                beat2Duration: beat2Duration,
                beat3Duration: beat3Duration,
                screenHeight: screenHeight
            )
        }
    }
}

private struct PullBackRun: Identifiable, Equatable {
    let id: UUID
    let cardID: String
    let peakX: Double
    let fingerY: CGFloat
    let startTime: TimeInterval
}

private enum DragAxis {
    case horizontal
    case verticalUp
}

@MainActor
struct CatchUpDeckOverlay: View {
    private static let cardMaxWidth: CGFloat = 500
    private static let wideCardMaxWidth: CGFloat = 920
    private static let verticalCommitThreshold: Double = 95.0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("speechLocale") private var speechLocale = ""
    @AppStorage("finishOnPause") private var finishOnPause = false

    @Environment(DeskWindowState.self) private var window
    let store: CatchUpStore

    @GestureState private var isDraggingCard = false
    @State private var dragOffset: CGSize = .zero
    @State private var dragFingerY: CGFloat = 0.5
    @State private var dragAxis: DragAxis?
    @State private var crossedThreshold = false
    @State private var topCardSize: CGSize = .zero
    @State private var exitingGhost: ExitingCardGhost?
    @State private var pullBackRun: PullBackRun?
    @State private var choreographyTask: Task<Void, Never>?
    @State private var previousCardSnapshot: CatchUpCard?
    @State private var hintPulseActive = false
    @State private var hintPulseTask: Task<Void, Never>?
    @State private var voice = Voice()
    @State private var dictationTask: Task<Void, Never>?
    @State private var isComposerFocused = false

    private var isOpinionSlidingOut: Bool {
        store.engine[window.id].slideAsideOffset != .zero
    }

    private var isInputBlocked: Bool {
        exitingGhost?.committed == false || pullBackRun != nil || isOpinionSlidingOut
    }

    var body: some View {
        GeometryReader { geometry in
            let fullHeight = geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom
            let isLandscapeRegular = horizontalSizeClass == .regular
                && verticalSizeClass == .regular
                && geometry.size.width > fullHeight
                && geometry.size.width >= 760
            let maxCardWidth = isLandscapeRegular ? Self.wideCardMaxWidth : Self.cardMaxWidth
            let cardWidth = min(max(280, geometry.size.width - (isLandscapeRegular ? 64 : 32)), maxCardWidth)
            let referenceWidth = max(320.0, Double(min(geometry.size.width, Self.cardMaxWidth + 28)))
            let screenHeight = max(520, Double(geometry.size.height))
            let isCompactHeight = geometry.size.height < 520

            ZStack {
                Color(uiColor: .systemGroupedBackground)
                    .ignoresSafeArea()

                VStack(spacing: isCompactHeight ? 6 : 10) {
                    headerBar(cardWidth: cardWidth)
                        .zIndex(20)

                    if let currentCard = store.engine.card(in: window.id),
                       !(isComposerFocused && (dynamicTypeSize.isAccessibilitySize || verticalSizeClass == .compact)) {
                        swipeHintBar(
                            card: currentCard,
                            cardWidth: cardWidth,
                            referenceWidth: referenceWidth,
                            screenHeight: screenHeight
                        )
                        .zIndex(15)
                    }

                    cardDeckStage(
                        cardWidth: cardWidth,
                        prefersSideBySide: isLandscapeRegular,
                        referenceWidth: referenceWidth,
                        screenHeight: screenHeight
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.top, isCompactHeight ? 4 : 8)
                .padding(.bottom, isCompactHeight ? 8 : 16)
                .overlay(alignment: .top) {
                    if let notice = store.engine[window.id].blockedSwipeNotice {
                        blockedNoticeCapsule(notice)
                            .padding(.top, 54)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                            .zIndex(30)
                    }
                }
            }
            .onAppear {
                previousCardSnapshot = store.engine.card(in: window.id)
                handleDemoChoreographyChange(
                    store.activeDemoChoreography,
                    referenceWidth: referenceWidth,
                    screenHeight: screenHeight
                )
            }
            .onChange(of: store.activeDemoChoreography) { _, next in
                handleDemoChoreographyChange(
                    next,
                    referenceWidth: referenceWidth,
                    screenHeight: screenHeight
                )
            }
            .onChange(of: store.engine.card(in: window.id)?.id) { _, _ in
                let nextCard = store.engine.card(in: window.id)
                if CatchUpDeckEngine.didGestureCategoryChange(from: previousCardSnapshot, to: nextCard) {
                    store.triggerGestureModeChangedHaptic()
                    triggerHintPulse()
                }
                previousCardSnapshot = nextCard
                stopDictation()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase != .active, newPhase == .background || !voice.requesting {
                    stopDictation()
                }
            }
            .onChange(of: isDraggingCard) { _, dragging in
                if !dragging && (dragAxis != nil || crossedThreshold || dragOffset != .zero) {
                    snapBackInteractiveDrag(velocity: 0)
                }
            }
            .onChange(of: isOpinionSlidingOut) { _, slidingOut in
                if slidingOut {
                    resetInteractiveDrag()
                }
            }
            .onDisappear {
                choreographyTask?.cancel()
                hintPulseTask?.cancel()
                stopDictation()
            }
        }
    }

    private func headerBar(cardWidth: CGFloat) -> some View {
        HStack(spacing: 10) {
            Button {
                stopDictation()
                store.closeDeck(in: window.id, reduceMotion: reduceMotion)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color(uiColor: .separator).opacity(0.24), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("catchUpClose")
            .accessibilityIdentifier("catchUpCloseButton")

            Spacer(minLength: 4)

            headerCenterStatus(cardWidth: cardWidth)
                .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: store.engine.activePendingDispatch(in: window.id)?.id)

            Spacer(minLength: 4)

            undoRingButton
        }
        .frame(width: cardWidth)
    }

    @ViewBuilder
    private func headerCenterStatus(cardWidth: CGFloat) -> some View {
        if let pending = store.engine.activePendingDispatch(in: window.id) {
            HStack(spacing: 8) {
                Circle()
                    .fill(tintColor(for: pending.action?.tint ?? .positive))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: pendingStatusText(for: pending))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color(uiColor: .separator).opacity(0.24), lineWidth: 1)
            )
            .accessibilityIdentifier("catchUpPendingStatusCaption")
        } else {
            let awaitingReserve: CGFloat = store.engine.awaitingAgentReplyCount > 0 ? 72 : 0
            let maxDotsWidth = max(60, cardWidth - 184 - awaitingReserve)
            VStack(spacing: 4) {
                Text("catchUpDeckTitle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if store.engine.card(in: window.id) != nil {
                    HStack(spacing: 8) {
                        if !dynamicTypeSize.isAccessibilitySize {
                            progressDots(maxWidth: maxDotsWidth)
                        }
                        Text(verbatim: "\(store.engine[window.id].progressCurrentPosition)/\(max(1, store.engine[window.id].progressTotal))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondaryText)
                            .monospacedDigit()
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityIdentifier("catchUpProgressCounter")

                        if store.engine.awaitingAgentReplyCount > 0 {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(Color.blue)
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                                Text("catchUpAwaitingCount \(store.engine.awaitingAgentReplyCount)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.accentText)
                                    .monospacedDigit()
                            }
                            .accessibilityIdentifier("catchUpAwaitingReplyIndicator")
                        }
                    }
                }
            }
        }
    }

    private func progressDots(maxWidth: CGFloat) -> some View {
        let dots = store.engine.progressDots(in: window.id)
        let standardTotal = CGFloat(max(0, dots.count - 1)) * 10 + 16
        let scale = standardTotal > maxWidth && standardTotal > 0 ? maxWidth / standardTotal : 1
        let dotWidth = 6 * scale
        let currentWidth = 16 * scale
        let dotHeight = max(4, 6 * scale)
        let spacing = 4 * scale
        return HStack(spacing: spacing) {
            ForEach(dots) { dot in
                Capsule(style: .continuous)
                    .fill(dotColor(for: dot))
                    .frame(width: dot.isCurrent ? currentWidth : dotWidth, height: dotHeight)
            }
        }
        .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: dots)
        .accessibilityHidden(true)
    }

    private func dotColor(for dot: CatchUpProgressDot) -> Color {
        if dot.isCurrent {
            return .primary
        }
        switch dot.triage {
        case .acknowledged, .answered:
            return .green
        case .awaitingAgentReply, .agentReplyArrived:
            return .blue
        case .snoozed:
            return .orange
        case .unread, .pendingSend:
            return Color(uiColor: .tertiaryLabel)
        }
    }

    private var undoRingButton: some View {
        let pending = store.engine.activePendingDispatch(in: window.id)
        let remaining = pending?.remainingFraction(at: store.now, graceInterval: store.engine.graceInterval) ?? 0
        let ringTint = tintColor(for: pending?.action?.tint ?? .positive)
        let enabled = store.engine.canUndo(at: store.now, in: window.id)

        return Button {
            choreographyTask?.cancel()
            exitingGhost = nil
            resetInteractiveDrag()
            if let pending {
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    store.undoPending(id: pending.id, in: window.id)
                }
            } else {
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    store.undoLastSwipe(in: window.id)
                }
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                Circle()
                    .strokeBorder(Color(uiColor: .separator).opacity(0.24), lineWidth: 1)

                if pending != nil {
                    Circle()
                        .trim(from: 0, to: CGFloat(remaining))
                        .stroke(ringTint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(1.5)
                        .animation(AppMotion.linearProgress(), value: remaining)
                }

                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(enabled ? .primary : .tertiary)
            }
            .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.45)
        .accessibilityLabel("catchUpUndo")
        .accessibilityIdentifier("catchUpUndoButton")
    }

    private func blockedNoticeCapsule(_ notice: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.warningText)
                .accessibilityHidden(true)
            Text(verbatim: notice)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 10, y: 4)
    }

    @ViewBuilder
    private func swipeHintBar(
        card: CatchUpCard,
        cardWidth: CGFloat,
        referenceWidth: Double,
        screenHeight: Double
    ) -> some View {
        let leftAction = card.swipeAction(for: .left)
        let upAction = card.swipeAction(for: .up)
        let rightAction = card.swipeAction(for: .right)
        let activeDirection = activeSwipeDirection(for: card)

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                if let leftAction {
                    swipeHintButton(
                        card: card,
                        action: leftAction,
                        activeDirection: activeDirection,
                        isAccessibilitySize: true,
                        referenceWidth: referenceWidth,
                        screenHeight: screenHeight
                    )
                }
                if let upAction {
                    swipeHintButton(
                        card: card,
                        action: upAction,
                        activeDirection: activeDirection,
                        isAccessibilitySize: true,
                        referenceWidth: referenceWidth,
                        screenHeight: screenHeight
                    )
                }
                if let rightAction {
                    swipeHintButton(
                        card: card,
                        action: rightAction,
                        activeDirection: activeDirection,
                        isAccessibilitySize: true,
                        referenceWidth: referenceWidth,
                        screenHeight: screenHeight
                    )
                }
            }
            .padding(.horizontal, 18)
            .frame(width: cardWidth, alignment: .leading)
            .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: activeDirection)
            .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: hintPulseActive)
        } else {
            HStack(spacing: 8) {
                Group {
                    if let leftAction {
                        swipeHintButton(
                            card: card,
                            action: leftAction,
                            activeDirection: activeDirection,
                            isAccessibilitySize: false,
                            referenceWidth: referenceWidth,
                            screenHeight: screenHeight
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let upAction {
                    swipeHintButton(
                        card: card,
                        action: upAction,
                        activeDirection: activeDirection,
                        isAccessibilitySize: false,
                        referenceWidth: referenceWidth,
                        screenHeight: screenHeight
                    )
                }

                Group {
                    if let rightAction {
                        swipeHintButton(
                            card: card,
                            action: rightAction,
                            activeDirection: activeDirection,
                            isAccessibilitySize: false,
                            referenceWidth: referenceWidth,
                            screenHeight: screenHeight
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .frame(width: cardWidth)
            .frame(minHeight: 44)
            .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: activeDirection)
            .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: hintPulseActive)
        }
    }

    private func swipeHintButton(
        card: CatchUpCard,
        action: CatchUpSwipeAction,
        activeDirection: CatchUpSwipeDirection?,
        isAccessibilitySize: Bool,
        referenceWidth: Double,
        screenHeight: Double
    ) -> some View {
        let iconName: String
        let tint: Color
        let identifier: String
        let alignment: Alignment
        let textAlignment: TextAlignment
        switch action.direction {
        case .left:
            iconName = "arrow.left"
            tint = .warningText
            identifier = "catchUpSwipeLeftButton"
            alignment = .leading
            textAlignment = .leading
        case .up:
            iconName = "arrow.up"
            tint = .accentText
            identifier = "catchUpDeferButton"
            alignment = isAccessibilitySize ? .leading : .center
            textAlignment = isAccessibilitySize ? .leading : .center
        case .right:
            iconName = "arrow.right"
            tint = .successText
            identifier = "catchUpSwipeRightButton"
            alignment = isAccessibilitySize ? .leading : .trailing
            textAlignment = isAccessibilitySize ? .leading : .trailing
        }

        return Button {
            if action.direction == .up {
                triggerDeferAction(
                    card: card,
                    action: action,
                    referenceWidth: referenceWidth,
                    screenHeight: screenHeight
                )
            } else {
                triggerDirectCommit(
                    card: card,
                    action: action,
                    referenceWidth: referenceWidth,
                    screenHeight: screenHeight
                )
            }
        } label: {
            HStack(spacing: isAccessibilitySize ? 6 : 4) {
                if action.direction == .right && !isAccessibilitySize {
                    Text(verbatim: action.hintLabel)
                        .font(.caption.weight(.semibold))
                        .multilineTextAlignment(textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: iconName)
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: iconName)
                        .font(isAccessibilitySize ? .system(size: 14, weight: .semibold) : .caption.weight(.semibold))
                        .accessibilityHidden(true)
                    Text(verbatim: action.hintLabel)
                        .font((isAccessibilitySize ? Font.caption2 : Font.caption).weight(.semibold))
                        .multilineTextAlignment(textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, (!isAccessibilitySize && action.direction == .up) ? 12 : 0)
            .frame(minWidth: 44, minHeight: 44, alignment: alignment)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(hintOpacity(direction: action.direction, active: activeDirection))
        .scaleEffect(!isAccessibilitySize && activeDirection == action.direction && !reduceMotion ? 1.06 : 1.0)
        .accessibilityLabel(Text(verbatim: action.badgeTitle))
        .accessibilityHint(Text(verbatim: action.accessibilityHintText))
        .accessibilityIdentifier(identifier)
    }

    private func hintOpacity(direction: CatchUpSwipeDirection, active: CatchUpSwipeDirection?) -> Double {
        guard let active else { return 1.0 }
        return active == direction ? 1.0 : 0.32
    }

    private func activeSwipeDirection(for card: CatchUpCard) -> CatchUpSwipeDirection? {
        if let override = store.syntheticDragDirectionOverride {
            return override
        }
        let effective = effectiveInteractiveOffset()
        if abs(effective.width) > 10 || effective.height < -10 {
            if effective.height < -12 && abs(effective.height) > abs(effective.width) && card.swipeAction(for: .up) != nil {
                return .up
            }
            if effective.width > 10 {
                return .right
            }
            if effective.width < -10 {
                return .left
            }
        }
        return nil
    }

    private func effectiveInteractiveOffset() -> CGSize {
        if dragOffset != .zero {
            return dragOffset
        }
        if store.syntheticDragOffset != .zero {
            return store.syntheticDragOffset
        }
        return .zero
    }

    private func cardDeckStage(
        cardWidth: CGFloat,
        prefersSideBySide: Bool,
        referenceWidth: Double,
        screenHeight: Double
    ) -> some View {
        ZStack {
            if store.engine.card(in: window.id) == nil && exitingGhost == nil {
                CatchUpSummaryView(
                    summary: store.engine.summary,
                    onReopen: {
                        withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                            store.reopenRemaining(in: window.id)
                        }
                    },
                    onClose: {
                        stopDictation()
                        store.closeDeck(in: window.id, reduceMotion: reduceMotion)
                    }
                )
                .frame(width: min(cardWidth, Self.cardMaxWidth))
            } else {
                if !reduceMotion, let third = store.engine.card(at: 2, in: window.id) {
                    cardFrame(card: third, isTopCard: false, cardWidth: cardWidth, prefersSideBySide: prefersSideBySide)
                        .scaleEffect(0.92)
                        .offset(y: 22)
                        .opacity(0.45)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .zIndex(1)
                }

                if !reduceMotion, let next = store.engine.card(at: 1, in: window.id) {
                    cardFrame(card: next, isTopCard: false, cardWidth: cardWidth, prefersSideBySide: prefersSideBySide)
                        .scaleEffect(0.96)
                        .offset(y: 11)
                        .opacity(0.78)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .zIndex(2)
                }

                if let current = store.engine.card(in: window.id) {
                    let hiddenByUncommittedGhost = exitingGhost != nil && exitingGhost?.committed == false && exitingGhost?.card.id == current.id
                    if !hiddenByUncommittedGhost {
                        topInteractiveCard(
                            card: current,
                            cardWidth: cardWidth,
                            prefersSideBySide: prefersSideBySide,
                            referenceWidth: referenceWidth,
                            screenHeight: screenHeight
                        )
                        .id(current.id)
                        .zIndex(3)
                    }
                }

                if let ghost = exitingGhost {
                    TimelineView(.animation) { timeline in
                        let now = timeline.date.timeIntervalSinceReferenceDate
                        let sample = ghost.sample(at: now)
                        let rotation = reduceMotion ? 0.0 : (sample.offsetX / max(1, ghost.referenceWidth)) * 8.0

                        cardFrame(card: ghost.card, isTopCard: false, cardWidth: cardWidth, prefersSideBySide: prefersSideBySide)
                            .overlay {
                                CatchUpPixelDissolveOverlay(
                                    action: ghost.action,
                                    progress: CGFloat(sample.fillProgress),
                                    fingerY: ghost.fingerY,
                                    animationTime: max(0, now - ghost.startTime),
                                    reduceMotion: reduceMotion
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                            }
                            .offset(
                                x: reduceMotion ? 0 : CGFloat(sample.offsetX),
                                y: reduceMotion ? 0 : CGFloat(sample.offsetY * AppMotion.SwipeChoreography.verticalOffsetScale)
                            )
                            .rotationEffect(.degrees(rotation))
                            .opacity(reduceMotion && sample.phase == .beat3Exit ? 0.0 : 1.0)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .zIndex(5)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func topInteractiveCard(
        card: CatchUpCard,
        cardWidth: CGFloat,
        prefersSideBySide: Bool,
        referenceWidth: Double,
        screenHeight: Double
    ) -> some View {
        if let pullBack = pullBackRun, pullBack.cardID == card.id {
            TimelineView(.animation) { timeline in
                let elapsed = max(0, timeline.date.timeIntervalSinceReferenceDate - pullBack.startTime)
                let state = AppMotion.SwipeChoreography.evaluatePullBack(
                    elapsed: elapsed,
                    peakX: pullBack.peakX
                )
                let dir: CatchUpSwipeDirection = state.offsetX >= 0 ? .right : .left
                let action = card.swipeAction(for: dir)
                let fill = AppMotion.SwipeChoreography.fillProgress(
                    horizontalOffset: state.offsetX,
                    referenceWidth: referenceWidth
                )
                let rotation = reduceMotion ? 0.0 : (state.offsetX / max(1, referenceWidth)) * 8.0

                cardFrame(card: card, isTopCard: true, cardWidth: cardWidth, prefersSideBySide: prefersSideBySide)
                    .overlay {
                        if let action, fill > 0.01 {
                            CatchUpPixelDissolveOverlay(
                                action: action,
                                progress: CGFloat(fill),
                                fingerY: pullBack.fingerY,
                                animationTime: elapsed,
                                reduceMotion: reduceMotion
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        }
                    }
                    .offset(
                        x: reduceMotion ? 0 : CGFloat(state.offsetX),
                        y: reduceMotion ? 0 : CGFloat(state.offsetY)
                    )
                    .rotationEffect(.degrees(rotation))
            }
        } else {
            let effective = effectiveInteractiveOffset()
            let slideAside = store.engine[window.id].slideAsideOffset
            let totalX = reduceMotion ? 0 : (effective.width + slideAside.width)
            let totalY = reduceMotion ? 0 : (effective.height * CGFloat(AppMotion.SwipeChoreography.verticalOffsetScale) + slideAside.height)
            let activeDir = activeSwipeDirection(for: card)
            let activeAction = activeDir.flatMap { card.swipeAction(for: $0) }
            let fill: CGFloat = {
                guard let activeAction else { return 0 }
                switch activeAction.direction {
                case .right, .left:
                    return CGFloat(
                        AppMotion.SwipeChoreography.fillProgress(
                            horizontalOffset: Double(effective.width),
                            referenceWidth: referenceWidth
                        )
                    )
                case .up:
                    return CGFloat(
                        AppMotion.SwipeChoreography.verticalFillProgress(
                            verticalOffset: Double(effective.height)
                        )
                    )
                }
            }()
            let fingerY = dragOffset != .zero ? dragFingerY : store.syntheticFingerY
            let rotation = reduceMotion ? 0.0 : (Double(totalX) / max(1, referenceWidth)) * 8.0

            cardFrame(card: card, isTopCard: true, cardWidth: cardWidth, prefersSideBySide: prefersSideBySide)
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { newSize in
                    if newSize != topCardSize {
                        topCardSize = newSize
                    }
                }
                .overlay {
                    if let activeAction, fill > 0.01 {
                        CatchUpPixelDissolveOverlay(
                            action: activeAction,
                            progress: fill,
                            fingerY: fingerY,
                            reduceMotion: reduceMotion
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    }
                }
                .modifier(HorizontalShakeEffect(shakes: reduceMotion ? 0 : CGFloat(store.engine[window.id].shakeTrigger)))
                .animation(AppMotion.resolve(AppMotion.press, reduceMotion: reduceMotion), value: store.engine[window.id].shakeTrigger)
                .offset(x: totalX, y: totalY)
                .rotationEffect(.degrees(rotation))
                .opacity(reduceMotion && isOpinionSlidingOut ? 0.0 : 1.0)
                .allowsHitTesting(!isOpinionSlidingOut)
                .gesture(
                    swipeGesture(
                        card: card,
                        referenceWidth: referenceWidth,
                        screenHeight: screenHeight
                    )
                )
                .accessibilityActions {
                    if let right = card.swipeAction(for: .right) {
                        Button(right.badgeTitle) {
                            triggerDirectCommit(card: card, action: right, referenceWidth: referenceWidth, screenHeight: screenHeight)
                        }
                    }
                    if let left = card.swipeAction(for: .left) {
                        Button(left.badgeTitle) {
                            triggerDirectCommit(card: card, action: left, referenceWidth: referenceWidth, screenHeight: screenHeight)
                        }
                    }
                    if let up = card.swipeAction(for: .up) {
                        Button(up.badgeTitle) {
                            triggerDeferAction(card: card, action: up, referenceWidth: referenceWidth, screenHeight: screenHeight)
                        }
                    }
                    if store.engine.canUndo(at: store.now, in: window.id) {
                        Button("catchUpUndo") {
                            store.undoLastSwipe(in: window.id)
                        }
                    }
                }
        }
    }

    private func cardFrame(card: CatchUpCard, isTopCard: Bool, cardWidth: CGFloat, prefersSideBySide: Bool) -> some View {
        var displayCard = card
        if displayCard.status != .failed {
            displayCard.failureReason = nil
        }
        let isDemoDictating = store.demoVoiceListening && store.demoVoiceCardID == card.id
        let voiceState = CatchUpVoiceInputState(
            isListening: (isTopCard && voice.listening) || isDemoDictating,
            isFinishing: isTopCard && voice.finishing,
            partialText: isDemoDictating ? store.demoVoiceDraft : "",
            warning: isTopCard ? voice.warning : nil
        )
        let callbacks = CatchUpCardCallbacks(
            draftText: { store.draftText(for: card.id) },
            setDraftText: { store.setDraftText($0, for: card.id) },
            submitChoice: { store.submitChoice(cardID: card.id, option: $0, reduceMotion: reduceMotion) },
            submitMultipleChoices: { store.submitMultipleChoices(cardID: card.id, options: $0, reduceMotion: reduceMotion) },
            submitRejectAllOpinion: { store.submitRejectAllOpinion(cardID: card.id, reduceMotion: reduceMotion) },
            submitRetrySkipped: { store.submitRetrySkipped(cardID: card.id, reduceMotion: reduceMotion) },
            submitFreeformReply: { store.submitFreeformReply(cardID: card.id, in: window.id, text: $0, reduceMotion: reduceMotion) },
            retryFailedReply: { store.retryFailedReply(cardID: card.id, in: window.id, reduceMotion: reduceMotion) },
            toggleDictation: { toggleDictation(for: card.id) },
            stopDictation: { toggleDictation(for: card.id) },
            composerFocusChanged: { focused in
                isComposerFocused = focused
            }
        )
        return CatchUpCardContentView(
            card: displayCard,
            isTopCard: isTopCard,
            prefersSideBySide: prefersSideBySide,
            voiceState: voiceState,
            callbacks: callbacks
        )
        .frame(width: cardWidth)
        .frame(maxHeight: .infinity)
        .shadow(color: Color.black.opacity(0.10), radius: 16, y: 8)
    }

    private func swipeGesture(
        card: CatchUpCard,
        referenceWidth: Double,
        screenHeight: Double
    ) -> some Gesture {
        DragGesture(minimumDistance: 16)
            .updating($isDraggingCard) { _, state, _ in
                state = true
            }
            .onChanged { value in
                guard !isInputBlocked else { return }
                let dx = value.translation.width
                let dy = value.translation.height

                if dragAxis == nil {
                    if abs(dx) >= 12 && abs(dx) >= abs(dy) * 1.15 {
                        dragAxis = .horizontal
                    } else if dy <= -14 && abs(dy) > abs(dx) * 1.25 && card.swipeAction(for: .up) != nil {
                        dragAxis = .verticalUp
                    } else {
                        return
                    }
                }

                let measuredHeight = topCardSize.height > 1 ? topCardSize.height : max(240.0, CGFloat(screenHeight) * 0.65)
                dragFingerY = max(0.08, min(0.92, value.location.y / measuredHeight))

                switch dragAxis {
                case .horizontal:
                    let direction: CatchUpSwipeDirection = dx >= 0 ? .right : .left
                    if card.swipeAction(for: direction) != nil {
                        let mappedX = AppMotion.SwipeChoreography.stickyHorizontalOffset(
                            rawTranslation: Double(dx),
                            referenceWidth: referenceWidth
                        )
                        dragOffset = CGSize(width: mappedX, height: dy * 0.14)
                        let threshold = AppMotion.SwipeChoreography.thresholdDistance(referenceWidth: referenceWidth)
                        updateThresholdHaptic(distance: abs(mappedX), threshold: threshold)
                    } else {
                        dragOffset = CGSize(width: dx * 0.14, height: 0)
                    }
                case .verticalUp:
                    let clampedY = min(0, dy)
                    dragOffset = CGSize(width: dx * 0.15, height: clampedY)
                    updateThresholdHaptic(
                        distance: Double(-clampedY),
                        threshold: Self.verticalCommitThreshold
                    )
                case .none:
                    break
                }
            }
            .onEnded { value in
                guard !isInputBlocked, let axis = dragAxis else {
                    resetInteractiveDrag()
                    return
                }
                let dx = Double(value.translation.width)
                let dy = Double(value.translation.height)
                let predictedDx = Double(value.predictedEndTranslation.width)
                let predictedDy = Double(value.predictedEndTranslation.height)

                switch axis {
                case .horizontal:
                    let direction: CatchUpSwipeDirection = dx >= 0 ? .right : .left
                    guard let action = card.swipeAction(for: direction) else {
                        if abs(dx) > 28 {
                            store.notifyBlockedSwipe(in: window.id)
                        }
                        snapBackInteractiveDrag(velocity: 0)
                        return
                    }
                    let commitThreshold = AppMotion.SwipeChoreography.thresholdDistance(referenceWidth: referenceWidth)
                    let currentX = Double(dragOffset.width)
                    let sign: Double = dx >= 0 ? 1.0 : -1.0
                    let sameSign = (dx > 0 && predictedDx > 0) || (dx < 0 && predictedDx < 0)
                    let flickBoost = max(0.0, sign * (predictedDx - dx))
                    let passedDistance = sameSign && (abs(currentX) >= commitThreshold || abs(dx) >= commitThreshold)
                    let passedFlick = sameSign && abs(dx) > 16.0 && abs(predictedDx) >= commitThreshold

                    if passedDistance || passedFlick {
                        launchSwipeExit(
                            card: card,
                            action: action,
                            startX: currentX,
                            startY: Double(dragOffset.height),
                            fingerY: dragFingerY,
                            referenceWidth: referenceWidth,
                            screenHeight: screenHeight,
                            beat1Duration: 0,
                            beat2Duration: AppMotion.SwipeChoreography.beat2Duration(flickBoost: flickBoost),
                            beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration,
                            demoID: nil
                        )
                    } else {
                        snapBackInteractiveDrag(velocity: (predictedDx - dx) / 400.0)
                    }
                case .verticalUp:
                    guard let action = card.swipeAction(for: .up) else {
                        snapBackInteractiveDrag(velocity: 0)
                        return
                    }
                    let currentY = Double(dragOffset.height)
                    let sameSignUp = dy < 0 && predictedDy < 0
                    let flickBoost = max(0.0, -(predictedDy - dy))
                    let passedDistance = sameSignUp && dy <= -Self.verticalCommitThreshold
                    let passedFlick = sameSignUp && -dy > 16.0 && predictedDy <= -140.0

                    if passedDistance || passedFlick {
                        launchSwipeExit(
                            card: card,
                            action: action,
                            startX: Double(dragOffset.width),
                            startY: currentY,
                            fingerY: 0.5,
                            referenceWidth: referenceWidth,
                            screenHeight: screenHeight,
                            beat1Duration: 0,
                            beat2Duration: AppMotion.SwipeChoreography.beat2Duration(flickBoost: flickBoost),
                            beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration,
                            demoID: nil
                        )
                    } else {
                        snapBackInteractiveDrag(velocity: (predictedDy - dy) / 400.0)
                    }
                }
            }
    }

    private func updateThresholdHaptic(distance: Double, threshold: Double) {
        if !crossedThreshold && distance >= threshold {
            crossedThreshold = true
            store.triggerThresholdCrossedHaptic()
        } else if crossedThreshold && distance < threshold * 0.85 {
            crossedThreshold = false
            store.triggerThresholdRetreatedHaptic()
        }
    }

    private func resetInteractiveDrag() {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            dragOffset = .zero
            dragAxis = nil
            crossedThreshold = false
        }
    }

    private func snapBackInteractiveDrag(velocity: Double) {
        dragAxis = nil
        crossedThreshold = false
        withAnimation(AppMotion.resolve(AppMotion.release(initialVelocity: velocity), reduceMotion: reduceMotion)) {
            dragOffset = .zero
        }
    }

    private func triggerDeferAction(
        card: CatchUpCard,
        action: CatchUpSwipeAction,
        referenceWidth: Double,
        screenHeight: Double
    ) {
        guard !isInputBlocked else { return }
        launchSwipeExit(
            card: card,
            action: action,
            startX: 0,
            startY: 0,
            fingerY: 0.5,
            referenceWidth: referenceWidth,
            screenHeight: screenHeight,
            beat1Duration: 0.22,
            beat2Duration: AppMotion.SwipeChoreography.beat2FastFlickDuration,
            beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration,
            demoID: nil
        )
    }

    private func triggerDirectCommit(
        card: CatchUpCard,
        action: CatchUpSwipeAction,
        referenceWidth: Double,
        screenHeight: Double
    ) {
        guard !isInputBlocked else { return }
        launchSwipeExit(
            card: card,
            action: action,
            startX: 0,
            startY: 0,
            fingerY: 0.5,
            referenceWidth: referenceWidth,
            screenHeight: screenHeight,
            beat1Duration: 0.20,
            beat2Duration: AppMotion.SwipeChoreography.beat2FastFlickDuration,
            beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration,
            demoID: nil
        )
    }

    private func launchSwipeExit(
        card: CatchUpCard,
        action: CatchUpSwipeAction,
        startX: Double,
        startY: Double,
        fingerY: CGFloat,
        referenceWidth: Double,
        screenHeight: Double,
        beat1Duration: Double,
        beat2Duration: Double,
        beat3Duration: Double,
        demoID: UUID?,
        startTime: TimeInterval = Date.timeIntervalSinceReferenceDate
    ) {
        choreographyTask?.cancel()
        resetInteractiveDrag()

        if reduceMotion {
            guard store.engine.card(in: window.id)?.id == card.id else {
                if let demoID {
                    store.completeActiveDemoChoreography(id: demoID)
                }
                return
            }
            withAnimation(AppMotion.reducedFade) {
                _ = store.commitSwipe(action.direction, in: window.id, playCommitHaptic: true)
            }
            if let demoID {
                store.completeActiveDemoChoreography(id: demoID)
            }
            return
        }

        let ghostID = UUID()
        exitingGhost = ExitingCardGhost(
            id: ghostID,
            card: card,
            action: action,
            startOffsetX: startX,
            startOffsetY: startY,
            fingerY: fingerY,
            referenceWidth: referenceWidth,
            screenHeight: screenHeight,
            beat1Duration: beat1Duration,
            beat2Duration: beat2Duration,
            beat3Duration: beat3Duration,
            startTime: startTime,
            committed: false
        )

        if beat1Duration <= 0 {
            store.triggerFullFillCommitHaptic(direction: action.direction)
        }

        choreographyTask = Task {
            if beat1Duration > 0 {
                try? await Task.sleep(nanoseconds: UInt64(beat1Duration * 1_000_000_000))
                guard !Task.isCancelled else { return }
                guard store.engine.card(in: window.id)?.id == card.id else {
                    if exitingGhost?.id == ghostID {
                        exitingGhost = nil
                    }
                    if let demoID {
                        store.completeActiveDemoChoreography(id: demoID)
                    }
                    return
                }
                store.triggerFullFillCommitHaptic(direction: action.direction)
            }

            if beat2Duration > 0 {
                try? await Task.sleep(nanoseconds: UInt64(beat2Duration * 1_000_000_000))
                guard !Task.isCancelled else { return }
            }

            guard store.engine.card(in: window.id)?.id == card.id else {
                if exitingGhost?.id == ghostID {
                    exitingGhost = nil
                }
                if let demoID {
                    store.completeActiveDemoChoreography(id: demoID)
                }
                return
            }

            store.triggerSwipeExitStartedHaptic()
            if exitingGhost?.id == ghostID {
                exitingGhost?.committed = true
            }
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                _ = store.commitSwipe(action.direction, in: window.id, playCommitHaptic: false)
            }

            try? await Task.sleep(nanoseconds: UInt64((beat3Duration + 0.03) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if exitingGhost?.id == ghostID {
                exitingGhost = nil
            }
            if let demoID {
                store.completeActiveDemoChoreography(id: demoID)
            }
        }
    }

    private func handleDemoChoreographyChange(
        _ demo: CatchUpDemoChoreography?,
        referenceWidth: Double,
        screenHeight: Double
    ) {
        guard let demo, let card = store.engine.card(in: window.id), card.id == demo.cardID else { return }
        switch demo.kind {
        case .threeBeatSwipe(let direction, let fingerY, let beat1, let beat2, let beat3):
            guard let action = card.swipeAction(for: direction) else {
                store.completeActiveDemoChoreography(id: demo.id)
                return
            }
            launchSwipeExit(
                card: card,
                action: action,
                startX: 0,
                startY: 0,
                fingerY: fingerY,
                referenceWidth: referenceWidth,
                screenHeight: screenHeight,
                beat1Duration: beat1,
                beat2Duration: beat2,
                beat3Duration: beat3,
                demoID: demo.id,
                startTime: demo.startTime
            )
        case .pullBack(let peakFraction, let fingerY):
            choreographyTask?.cancel()
            let runID = UUID()
            let peakX = Double(peakFraction) * referenceWidth
            pullBackRun = PullBackRun(
                id: runID,
                cardID: card.id,
                peakX: peakX,
                fingerY: fingerY,
                startTime: demo.startTime
            )
            choreographyTask = Task {
                try? await Task.sleep(nanoseconds: 870_000_000)
                guard !Task.isCancelled else { return }
                if pullBackRun?.id == runID {
                    pullBackRun = nil
                }
                store.completeActiveDemoChoreography(id: demo.id)
            }
        }
    }

    private func triggerHintPulse() {
        hintPulseTask?.cancel()
        hintPulseActive = true
        hintPulseTask = Task {
            try? await Task.sleep(nanoseconds: 520_000_000)
            guard !Task.isCancelled else { return }
            hintPulseActive = false
        }
    }

    private func toggleDictation(for cardID: String) {
        if voice.listening {
            voice.finish()
            return
        }
        let existing = store.draftText(for: cardID)
        let prefix = existing.isEmpty ? "" : existing + " "
        dictationTask?.cancel()
        dictationTask = Task {
            guard !Task.isCancelled else { return }
            let lang = Voice.dictationLanguage(speechLocale)
            await voice.listen(lang, autoFinish: finishOnPause) { transcript in
                store.setDraftText(prefix + transcript, for: cardID)
            }
        }
    }

    private func stopDictation() {
        dictationTask?.cancel()
        dictationTask = nil
        voice.stop()
    }

    private func pendingActionLabel(for pending: CatchUpPendingUndo) -> String {
        guard let action = pending.action else {
            return AppStrings.text("catchUpPendingDecisionFallback", defaultValue: "결정")
        }
        switch action.submission {
        case .selection(_, let labels):
            if labels.isEmpty {
                return AppStrings.text("catchUpActionSelectNone", defaultValue: "모두 선택 안 함")
            }
            if labels.count == 1 {
                return labels[0]
            }
            return AppStrings.format("catchUpPendingRecommendedCountFormat", defaultValue: "추천 %lld개", Int64(labels.count))
        case .rejectAllOpinion(let text):
            return text
        case .freeformReply(let text):
            return text
        case .retrySkipped:
            return AppStrings.text("catchUpRetryRequestText", defaultValue: "다시 해 줘")
        case .retryFailed:
            return AppStrings.text("catchUpPendingResend", defaultValue: "다시 보내기")
        case .none:
            return action.hintLabel
        }
    }

    private func pendingStatusText(for pending: CatchUpPendingUndo) -> String {
        let label = pendingActionLabel(for: pending)
        let seconds = max(1, Int(ceil(pending.dispatchAt?.timeIntervalSince(store.now) ?? 0)))
        return AppStrings.format("catchUpPendingSendFormat", defaultValue: "%@ · %lld초 뒤 보냄", label, Int64(seconds))
    }

    private func tintColor(for tint: CatchUpOverlayTint) -> Color {
        switch tint {
        case .positive: .green
        case .caution: .orange
        case .deferNeutral: .blue
        }
    }
}

struct CatchUpVoiceInputState: Equatable {
    let isListening: Bool
    let isFinishing: Bool
    let partialText: String
    let warning: LocalizedStringKey?
}

@MainActor
struct CatchUpCardCallbacks {
    let draftText: @MainActor () -> String
    let setDraftText: @MainActor (String) -> Void
    let submitChoice: @MainActor (CatchUpChoiceOption) -> Void
    let submitMultipleChoices: @MainActor ([CatchUpChoiceOption]) -> Void
    let submitRejectAllOpinion: @MainActor () -> Void
    let submitRetrySkipped: @MainActor () -> Void
    let submitFreeformReply: @MainActor (String) -> Void
    let retryFailedReply: @MainActor () -> Void
    let toggleDictation: @MainActor () -> Void
    let stopDictation: @MainActor () -> Void
    let composerFocusChanged: @MainActor (Bool) -> Void
}

@MainActor
private struct CatchUpSummaryView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct SummaryRow: Identifiable {
        let id: String
        let icon: String
        let tint: Color
        let labelKey: LocalizedStringKey
        let count: Int
    }

    let summary: CatchUpDeckSummary
    let onReopen: () -> Void
    let onClose: () -> Void

    private var summaryRows: [SummaryRow] {
        var rows: [SummaryRow] = []
        if summary.arrivedAgentReplyCount > 0 {
            rows.append(SummaryRow(id: "arrived", icon: "envelope.badge.fill", tint: .accentText, labelKey: "catchUpNewReplyArrived", count: summary.arrivedAgentReplyCount))
        }
        if summary.awaitingAgentReplyCount > 0 {
            rows.append(SummaryRow(id: "awaiting", icon: "clock.fill", tint: .accentText, labelKey: "catchUpAwaitingReply", count: summary.awaitingAgentReplyCount))
        }
        if summary.unansweredReplyCount > 0 {
            rows.append(SummaryRow(id: "unanswered", icon: "questionmark.bubble.fill", tint: .warningText, labelKey: "catchUpSummaryUnansweredRow", count: summary.unansweredReplyCount))
        }
        if summary.snoozedCount > 0 {
            rows.append(SummaryRow(id: "snoozed", icon: "bookmark.fill", tint: .warningText, labelKey: "catchUpSummarySnoozedRow", count: summary.snoozedCount))
        }
        return rows
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            summaryCardContent
            ScrollView {
                summaryCardContent
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 14, y: 6)
    }

    private var summaryCardContent: some View {
        VStack(spacing: 18) {
                Image(systemName: summary.isAllClear ? "checkmark" : "tray.full.fill")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(summary.isAllClear ? .successText : .accentText)
                    .frame(width: 64, height: 64)
                    .background((summary.isAllClear ? Color.green : Color.blue).opacity(0.14), in: Circle())
                    .accessibilityHidden(true)

                VStack(spacing: 6) {
                    Text(summary.isAllClear ? "catchUpSummaryAllClear" : "catchUpSummaryRoundFinished")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Group {
                        if summary.isAllClear {
                            Text("catchUpSummaryAllClearDetail")
                        } else {
                            Text(verbatim: summary.headlineText)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if !summaryRows.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(summaryRows) { row in
                            AdaptiveAccessibilityStack(horizontalAlignment: .center, verticalAlignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                                HStack(spacing: 12) {
                                    Image(systemName: row.icon)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(row.tint)
                                        .frame(width: 28, height: 28)
                                        .background(row.tint.opacity(0.14), in: Circle())
                                        .accessibilityHidden(true)
                                    Text(row.labelKey)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if !dynamicTypeSize.isAccessibilitySize {
                                    Spacer(minLength: 8)
                                }
                                Text("catchUpItemCount \(row.count)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(row.tint)
                                    .monospacedDigit()
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 40 : 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                Color(uiColor: .tertiarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                        }
                    }
                }

                VStack(spacing: 10) {
                    if summary.totalRemainingCount > 0 {
                        Button(action: onReopen) {
                            Text(summary.arrivedAgentReplyCount > 0 ? "catchUpViewNewReplies" : "catchUpReopenRemaining")
                                .font(.headline)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.accentFill)
                        .controlSize(.large)
                        .accessibilityIdentifier("catchUpReopenRemainingButton")

                        Button(action: onClose) {
                            Text("catchUpBackToChat")
                                .font(.headline)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(TintedButtonStyle())
                        .controlSize(.large)
                        .accessibilityIdentifier("catchUpBackToChatButton")
                    } else {
                        Button(action: onClose) {
                            Text("catchUpBackToChat")
                                .font(.headline)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.accentFill)
                        .controlSize(.large)
                        .accessibilityIdentifier("catchUpBackToChatButton")
                    }
                }
            }
            .padding(24)
        }
    }
