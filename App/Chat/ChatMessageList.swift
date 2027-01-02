import SwiftUI

struct ChatMessageList: View {
    private static let workingStatusID = "chat-working-status"
    nonisolated private static let scrollSpaceName = "chatScroll"

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var openMessages: Set<String> = []
    @State private var position = ScrollPosition(idType: String.self)

    let model: ChatModel
    let voice: Voice
    let catchUpStore: CatchUpStore
    let showsCards: Bool
    let composerFocused: Bool
    @Binding var search: ChatSearchState
    @Binding var showingAgentPicker: Bool
    @FocusState.Binding var searchFocused: Bool
    let onPreviewImage: (String, Data) -> Void

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollViewReader { proxy in
                let conversationKey = model.currentConversationKey
                ScrollView {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 14) {
                            conversationRows
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: ReadableColumn.maxWidth)
                        .frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGFloat.self) { geo in
                            geo.frame(in: .named(Self.scrollSpaceName)).maxY
                        } action: { maxY in
                            guard conversationKey == model.currentConversationKey else { return }
                            if model.scroll.updateContentMaxY(maxY) {
                                handleReachedBottom()
                            }
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            conversationRows
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: ReadableColumn.maxWidth)
                        .frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGFloat.self) { geo in
                            geo.frame(in: .named(Self.scrollSpaceName)).maxY
                        } action: { maxY in
                            guard conversationKey == model.currentConversationKey else { return }
                            if model.scroll.updateContentMaxY(maxY) {
                                handleReachedBottom()
                            }
                        }
                    }
                }
                .coordinateSpace(name: Self.scrollSpaceName)
                .accessibilityIdentifier("chatScroll")
                .onGeometryChange(for: CGFloat.self) { geo in
                    geo.size.height
                } action: { height in
                    let keepsBottom = !search.isActive
                        && !rows.isEmpty
                        && openMessages.isEmpty
                        && (composerFocused || model.notice != nil || model.offlineCache)
                    if model.scroll.updateViewportHeight(height, keepsBottom: keepsBottom) {
                        handleReachedBottom()
                    }
                }
                .scrollPosition($position)
                .defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(openMessages.isEmpty ? .bottom : .top, for: .sizeChanges)
                .onChange(of: model.currentConversationKey) { openMessages = [] }
                .onChange(of: composerFocused) { _, focused in
                    if focused {
                        model.scroll.keepBottomOnFocus(canScroll: !search.isActive && !rows.isEmpty && openMessages.isEmpty)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear {
                    performPendingScroll(using: proxy)
                }
                .onChange(of: model.scroll.requestToken) { _, _ in
                    performPendingScroll(using: proxy)
                }
                .id(conversationKey)
                .onDisappear {
                    model.scroll.stopSettling()
                }
            }

            if showsFloatingScrollButton {
                floatingScrollPill
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .animation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion), value: showsFloatingScrollButton)
        .animation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion), value: model.scroll.hasUnreadBelow)
        .safeAreaInset(edge: .top, spacing: 0) {
            if search.isShowing && !model.hasMissingSelection {
                ChatSearchBar(search: $search, searchFocused: $searchFocused, matchCount: displayedRows.count)
            }
        }
    }

    @ViewBuilder
    private var conversationRows: some View {
        if catchUpStore.showsBundleBanner {
            CatchUpBundleBanner(store: catchUpStore)
                .padding(.top, 4)
        }

        ChatMissingSelectionBanner(model: model, showingAgentPicker: $showingAgentPicker)

        if model.nextBefore != nil && !model.hasMissingSelection && !search.isActive {
            loadOlderButton
        }

        let rows = displayedRows
        if search.isActive && rows.isEmpty && !model.hasMissingSelection {
            ChatNoSearchMatches()
        } else if rows.isEmpty && !model.hasMissingSelection {
            ChatEmptyConversation(model: model)
        } else {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if ChatTimeline.startsNewDay(
                    row.createdAt,
                    after: index == 0 ? nil : rows[index - 1].createdAt
                ), let day = ChatTimeline.dayLabel(row.createdAt, locale: locale) {
                    ChatDateSeparator(label: day)
                }
                let viewportHeight = model.scroll.viewportHeight
                content(row)
                .id(row.id)
                .onGeometryChange(for: CGFloat?.self) { geo in
                    let frame = geo.frame(in: .named(Self.scrollSpaceName))
                    guard viewportHeight > 0,
                          frame.maxY > 0,
                          frame.minY < viewportHeight else {
                        return nil
                    }
                    return frame.midY
                } action: { midY in
                    model.scroll.setVisible(row.id, midY: midY)
                }
                .onDisappear {
                    model.scroll.setVisible(row.id, midY: nil)
                }
            }
        }

        if model.isSelectedAgentWorking {
            ChatWorkingStatus(model: model)
                .id(Self.workingStatusID)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private func content(_ row: ChatRow) -> some View {
        switch row {
        case .message(let message):
            MessageRow(
                message: message,
                agent: model.selectedAgent,
                locale: locale,
                isSpeaking: voice.playing,
                expanded: Binding(
                    get: { openMessages.contains(message.id) },
                    set: { open in
                        if open { openMessages.insert(message.id) } else { openMessages.remove(message.id) }
                    }
                ),
                onReadAloud: {
                    if voice.playing {
                        voice.stop()
                    } else {
                        voice.play(message.text)
                    }
                    if voice.warning == nil {
                        AppHaptics.shared.tapFeedback()
                    } else {
                        AppHaptics.shared.replyFailed()
                    }
                },
                onPreviewImage: onPreviewImage
            )
        case .card(let session, let question):
            AgentCardView(session: session, question: question) { source in
                AnyView(MarkdownMessageText(source: source, font: CardFont.body))
            }
        }
    }

    private var rows: [ChatRow] { model.rows(showsCards: showsCards) }

    private var displayedRows: [ChatRow] {
        search.isActive ? rows.filter { $0.matches(search.query) } : rows
    }

    private var showsFloatingScrollButton: Bool {
        model.connected && !search.isActive && !rows.isEmpty && !model.scroll.isNearBottom && !(verticalSizeClass == .compact && composerFocused)
    }

    private func performPendingScroll(using proxy: ScrollViewProxy) {
        guard let target = model.scroll.takePendingTarget() else { return }
        let anchor = model.scroll.pendingAnchor
        let animated = model.scroll.pendingAnimated
        let requestToken = model.scroll.requestToken
        let conversationKey = model.currentConversationKey
        model.scroll.stopSettling()

        if target == ChatScroll.bottomID {
            guard lastRowID != nil else {
                model.scroll.finishPinning()
                return
            }
            if animated {
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    position.scrollTo(edge: .bottom)
                }
            } else {
                position.scrollTo(edge: .bottom)
            }
            model.scroll.settle {
                defer {
                    if model.scroll.requestToken == requestToken {
                        model.scroll.finishPinning()
                    }
                }
                for _ in 0..<4 {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled,
                          model.scroll.requestToken == requestToken,
                          model.currentConversationKey == conversationKey,
                          let latestID = lastRowID else {
                        return
                    }
                    let needsScroll = model.scroll.pinningToBottom
                        ? !model.scroll.isSettledAtBottom
                        : !model.scroll.isNearBottom
                    if needsScroll || model.scroll.visibleMessageMidY[latestID] == nil {
                        position.scrollTo(edge: .bottom)
                    } else if !model.scroll.pinningToBottom {
                        return
                    }
                }
            }
        } else if animated {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                proxy.scrollTo(target, anchor: anchor)
            }
        } else {
            proxy.scrollTo(target, anchor: anchor)
        }
    }

    private var lastRowID: String? {
        model.isSelectedAgentWorking ? Self.workingStatusID : rows.last?.id
    }

    private func handleReachedBottom() {
        if model.scroll.hasUnreadBelow {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                model.scroll.hasUnreadBelow = false
            }
        }
        model.markLatestAssistantReadIfNeeded()
    }

    private var loadOlderButton: some View {
        HStack {
            Spacer()
            Button {
                model.loadOlderMessages()
            } label: {
                HStack(spacing: 8) {
                    if model.loadingOlder {
                        ProgressView()
                            .controlSize(.small)
                        Text("chatLoadingOlderMessages")
                    } else {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("chatLoadOlderMessages")
                    }
                }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
            .buttonStyle(TintedButtonStyle())
            .disabled(model.loadingOlder || model.offlineCache)
            .accessibilityIdentifier("loadOlderMessages")
            Spacer()
        }
    }

    private var floatingScrollPill: some View {
        Button {
            model.scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: true)
        } label: {
            if model.scroll.hasUnreadBelow {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.footnote.weight(.bold))
                    Text("chatNewReplyPill")
                        .font(.footnote.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(.accentFill, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
            } else {
                Image(systemName: "arrow.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().stroke(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.scroll.hasUnreadBelow ? Text("chatNewReplyPill") : Text("chatScrollToBottomLabel"))
        .accessibilityIdentifier(model.scroll.hasUnreadBelow ? "newReplyPill" : "scrollToBottom")
    }
}
