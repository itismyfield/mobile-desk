import SwiftUI

@MainActor
struct CatchUpCardContentView: View {
    let card: CatchUpCard
    let isTopCard: Bool
    var prefersSideBySide: Bool = false
    let voiceState: CatchUpVoiceInputState
    let callbacks: CatchUpCardCallbacks

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var composerFocused: Bool
    @State private var selectedOptionIDs: Set<String> = []

    private var showsSideBySideColumns: Bool {
        prefersSideBySide
            && !typeSize.isAccessibilitySize
            && card.isUnansweredQuestion
            && !card.suppressedDecisionLocally
            && !card.replyPhase.isSettled
            && card.question != nil
    }

    private var highlighted: CatchUpExchange? {
        guard card.triage == .agentReplyArrived,
              let exchange = card.latestReturnedAgentExchange,
              clean(exchange.agentReply) != nil else { return nil }
        return exchange
    }

    private var sending: Bool {
        if case .sending = card.replyPhase { return true }
        return card.isDecisionSubmissionInFlight || card.exchanges.contains(where: \.isSending)
    }

    private func clean(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        Group {
            if showsSideBySideColumns {
                sideBySideBody
            } else {
                singleColumnBody
            }
        }
        .opacity(isTopCard || !typeSize.isAccessibilitySize ? 1 : 0)
        .onChange(of: card.id) { _, _ in
            selectedOptionIDs = []
        }
        .onChange(of: composerFocused) { _, focused in
            callbacks.composerFocusChanged(focused)
        }
        .onDisappear {
            callbacks.composerFocusChanged(false)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
        .shadow(color: .primary.opacity(0.07), radius: 10, y: 4)
        .allowsHitTesting(isTopCard)
        .accessibilityHidden(!isTopCard)
    }

    private var sideBySideBody: some View {
        HStack(alignment: .top, spacing: 0) {
            storyScrollView(includeDecisions: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    decisions
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
                .scrollDismissesKeyboard(.interactively)
                if isTopCard {
                    Divider()
                    composer
                        .padding(.vertical, 12)
                        .padding(.leading, 18)
                        .padding(.trailing, 10)
                        .onAppear(perform: restoreDraft)
                        .onChange(of: card.id) { restoreDraft() }
                        .onChange(of: card.failedDraftText) { restoreDraft() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var singleColumnBody: some View {
        VStack(spacing: 0) {
            storyScrollView(includeDecisions: true)
            if isTopCard && (!typeSize.isAccessibilitySize || recording) {
                Divider()
                composer
                    .padding(.vertical, 12)
                    .padding(.leading, 18)
                    .padding(.trailing, 10)
                    .onAppear(perform: restoreDraft)
                    .onChange(of: card.id) { restoreDraft() }
                    .onChange(of: card.failedDraftText) { restoreDraft() }
            }
        }
    }

    private func storyScrollView(includeDecisions: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    if let highlighted, let reply = clean(highlighted.agentReply) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("catchUpNewReplyArrived", systemImage: "text.bubble.fill")
                                .font(CardFont.label)
                                .foregroundStyle(.tint)
                            markdown(reply)
                        }
                        .panel(.accentText)
                        .id(Anchor.answer)
                    }
                    if let summary = clean(card.summary) {
                        markdown(summary)
                    }
                    details
                    ForEach(card.exchanges) { exchange in
                        history(exchange).id(exchange.id)
                    }
                    if includeDecisions {
                        decisions
                        if isTopCard && typeSize.isAccessibilitySize && !recording {
                            Divider()
                            composer
                                .onAppear(perform: restoreDraft)
                                .onChange(of: card.id) { restoreDraft() }
                                .onChange(of: card.failedDraftText) { restoreDraft() }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }
            .accessibilityIdentifier(isTopCard ? "catchUpStoryScroll" : "")
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                guard isTopCard else { return }
                if highlighted != nil {
                    proxy.scrollTo(Anchor.answer, anchor: .top)
                } else if let latest = card.exchanges.last {
                    proxy.scrollTo(latest.id, anchor: .bottom)
                }
            }
            .onChange(of: card.exchanges) { old, new in
                guard isTopCard, let latest = new.last else { return }
                let arrived = clean(latest.agentReply) != nil &&
                    old.last?.agentReply != latest.agentReply
                guard new.count > old.count || arrived else { return }
                withAnimation(reduceMotion ? nil : AppMotion.morph) {
                    if arrived && highlighted?.id == latest.id {
                        proxy.scrollTo(Anchor.answer, anchor: .top)
                    } else {
                        proxy.scrollTo(latest.id, anchor: .bottom)
                    }
                }
            }
        }
        .id(card.id)
    }

    private enum Anchor { case answer }

    private var statusText: String {
        switch card.triage {
        case .agentReplyArrived: AppStrings.text("catchUpNewReplyArrived", defaultValue: "새 답 도착")
        case .awaitingAgentReply: AppStrings.text("catchUpAwaitingReply", defaultValue: "답 기다리는 중")
        default: card.status.localizedLabel
        }
    }

    private var header: some View {
        let compact = card.hasConversationContent && card.triage != .agentReplyArrived
        return VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            HStack(spacing: 12) {
                AgentBotAvatarView(agentID: card.agentID, status: card.status, size: compact ? 36 : 46)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(statusText)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.tint.opacity(0.12), in: Capsule())
                    Text("\(card.sourceLabel) · \(card.createdAtLabel)")
                        .font(CardFont.note)
                        .foregroundStyle(.secondaryText)
                }
            }
            .accessibilityElement(children: .combine)
            Text(card.title)
                .font(CardFont.title)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("catchUpCardTitle")
        }
    }

    private func markdown(_ source: String) -> some View {
        let lines = source.components(separatedBy: .newlines)
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(lines.indices, id: \.self) { index in
                let line = lines[index]
                let hashes = line.prefix(while: { $0 == "#" }).count
                let heading = (1...6).contains(hashes) && line.dropFirst(hashes).first == " "
                let raw = heading ? String(line.dropFirst(hashes + 1)) : line
                let content = try? AttributedString(markdown: raw, options: .init(
                    interpretedSyntax: .inlineOnlyPreservingWhitespace
                ))
                Text(content ?? AttributedString(raw))
                    .font(heading ? CardFont.title : CardFont.body)
                    .lineSpacing(CardFont.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var details: some View {
        if let metric = clean(card.headlineMetric) {
            Text(metric).font(.title3.weight(.semibold)).monospacedDigit()
        }
        if let badge = clean(card.headlineBadge) {
            notice(badge, card.headlineBadgeStatus)
        }
        if let reason = clean(card.skipReason) { notice(reason, .warning) }
        if let reason = clean(card.failureReason) { notice(reason, .failed) }
        ForEach(card.evidence) { item in
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                statusIcon(item.status)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.subheadline.weight(.medium))
                    if let subtitle = clean(item.subtitle) {
                        Text(subtitle).font(CardFont.note).foregroundStyle(.secondaryText)
                    }
                    if let metric = clean(item.metric) {
                        Text(metric).font(CardFont.body.monospacedDigit())
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func statusIcon(_ status: EvidenceStatus) -> some View {
        let symbol: (String, LocalizedStringKey) = switch status {
        case .neutral: ("info.circle", "catchUpEvidenceNeutral")
        case .pending: ("clock", "catchUpEvidencePending")
        case .warning: ("exclamationmark.triangle.fill", "catchUpEvidenceWarning")
        case .done: ("checkmark.circle.fill", "catchUpEvidenceDone")
        case .failed: ("xmark.circle.fill", "catchUpEvidenceFailed")
        }
        return Image(systemName: symbol.0)
            .foregroundStyle(status.color)
            .accessibilityLabel(symbol.1)
    }

    private func notice(_ text: String, _ status: EvidenceStatus) -> some View {
        HStack(alignment: .firstTextBaseline) {
            statusIcon(status)
            Text(text).font(.subheadline)
        }
        .panel(status.color)
        .accessibilityElement(children: .combine)
    }

    private func history(_ exchange: CatchUpExchange) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(exchange.userText)
                .font(CardFont.body)
                .lineSpacing(CardFont.leading)
                .padding(12)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 24)
            if exchange.isSending {
                ProgressView("catchUpSending")
            } else if let reply = clean(exchange.agentReply) {
                if exchange.id != highlighted?.id { markdown(reply) }
            } else if exchange.uncertainDelivery || clean(exchange.failureReason) != nil {
                notice(
                    clean(exchange.failureReason)
                        ?? AppStrings.text("catchUpDeliveryUnconfirmed", defaultValue: "전송 여부를 확인할 수 없습니다."),
                    exchange.uncertainDelivery ? .warning : .failed
                )
                if !exchange.decisionClosedElsewhere {
                    retry(callbacks.retryFailedReply)
                }
            }
        }
    }

    private func retry(_ action: @escaping @MainActor () -> Void) -> some View {
        Button {
            AppHaptics.shared.tapFeedback()
            action()
        } label: {
            Label("catchUpRetry", systemImage: "arrow.clockwise")
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(TintedButtonStyle())
        .disabled(sending)
    }

    @ViewBuilder private var decisions: some View {
        if card.isUnansweredQuestion && !card.suppressedDecisionLocally && !card.replyPhase.isSettled,
           let question = card.question {
            CatchUpChoices(question: question, selected: $selectedOptionIDs, callbacks: callbacks)
                .id(card.decisionRequestID ?? question.prompt)
                .disabled(sending)
        } else if card.status == .skipped || card.status == .stalled {
            retry(callbacks.submitRetrySkipped)
        }
    }

    private var recording: Bool {
        voiceState.isListening || voiceState.isFinishing
    }

    private func restoreDraft() {
        guard isTopCard, clean(callbacks.draftText()) == nil,
              let draft = card.failedDraftText, clean(draft) != nil else { return }
        callbacks.setDraftText(draft)
    }

    private func send() {
        guard isTopCard, !sending, !recording,
              let text = clean(callbacks.draftText()) else { return }
        AppHaptics.shared.tapFeedback()
        callbacks.submitFreeformReply(text)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let warning = voiceState.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .padding(8)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            if recording {
                HStack {
                    Image(systemName: "waveform")
                        .foregroundStyle(.dangerText)
                        .symbolEffect(.variableColor, isActive: voiceState.isListening && !reduceMotion)
                        .accessibilityHidden(true)
                    Text(voiceState.isFinishing ? "catchUpDictationFinishing" : "catchUpDictationListening")
                    if let partial = clean(voiceState.partialText) {
                        Text(partial).foregroundStyle(.secondaryText).lineLimit(2)
                    }
                }
                .font(.footnote)
            }
            AdaptiveAccessibilityStack(horizontalAlignment: .center, verticalAlignment: .leading, horizontalSpacing: 6, verticalSpacing: 8) {
                TextField("catchUpOpinionPlaceholder", text: Binding(
                    get: { callbacks.draftText() },
                    set: { callbacks.setDraftText($0) }
                ), prompt: Text("catchUpOpinionPlaceholder").foregroundStyle(.secondaryText), axis: .vertical)
                .font(CardFont.body)
                .lineLimit((typeSize.isAccessibilitySize ? 2 : 1)...4)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minWidth: 44, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill))
                        .onTapGesture { composerFocused = true }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
                )
                .submitLabel(.send)
                .focused($composerFocused)
                .onSubmit(send)
                .accessibilityIdentifier("catchUpReplyTextField")

                HStack(spacing: 6) {
                    if typeSize.isAccessibilitySize {
                        Spacer(minLength: 0)
                    }
                    Button {
                        AppHaptics.shared.tapFeedback()
                        if recording {
                            callbacks.stopDictation()
                        } else {
                            callbacks.toggleDictation()
                        }
                    } label: {
                        Image(systemName: recording ? "stop.circle.fill" : "mic.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(recording ? Color.dangerText : Color.accentText)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(voiceState.isFinishing)
                    .accessibilityLabel(recording ? "catchUpDictationStop" : "catchUpDictationStart")
                    .accessibilityIdentifier("catchUpVoiceButton")

                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(recording || sending || clean(callbacks.draftText()) == nil)
                    .accessibilityLabel("catchUpSend")
                    .accessibilityIdentifier("catchUpSendReplyButton")
                }
            }
        }
        .animation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion), value: recording)
    }
}

@MainActor
private struct CatchUpChoices: View {
    let question: CatchUpQuestion
    @Binding var selected: Set<String>
    let callbacks: CatchUpCardCallbacks

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !question.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(question.prompt).font(CardFont.title)
            }
            ForEach(question.options) { option in
                let checked = selected.contains(option.id)
                Button {
                    if question.multiple {
                        AppHaptics.shared.selectionChanged()
                        if checked {
                            selected.remove(option.id)
                        } else {
                            selected.insert(option.id)
                        }
                    } else {
                        AppHaptics.shared.tapFeedback()
                        callbacks.submitChoice(option)
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if question.multiple {
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(option.label).font(.subheadline.weight(.medium))
                            if let detail = option.detail, !detail.isEmpty {
                                Text(detail).font(CardFont.note).foregroundStyle(.secondaryText)
                            }
                            if question.isEffectiveRecommended(option) {
                                Text(option.recommendationBadgeText)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.tint.opacity(0.12), in: Capsule())
                            }
                        }
                        if !question.multiple {
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").foregroundStyle(.secondaryText)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .panel(checked ? .accentText : .secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("catchUpChoiceOption-\(option.id)")
                .accessibilityAddTraits(checked ? .isSelected : [])
            }
            if question.multiple {
                Button {
                    AppHaptics.shared.tapFeedback()
                    callbacks.submitMultipleChoices(question.options.filter { selected.contains($0.id) })
                } label: {
                    Text(selected.isEmpty ? "catchUpActionSelectNone" : "catchUpSelectionDone")
                        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentFill)
            } else if question.options.count >= 3 {
                Button {
                    AppHaptics.shared.tapFeedback()
                    callbacks.submitRejectAllOpinion()
                } label: {
                    Text("catchUpActionRejectAll").frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TintedButtonStyle())
            }
        }
    }
}

private extension EvidenceStatus {
    var color: Color {
        switch self {
        case .neutral: .secondaryText
        case .pending: .accentText
        case .warning: .warningText
        case .done: .successText
        case .failed: .dangerText
        }
    }
}

private extension View {
    func panel(_ color: Color) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
    }
}
