import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum AutomationsDemoMode: String, Sendable, Equatable {
    case list, sample
    case triggerSheet = "trigger-sheet"
    case editor

    static func current(arguments: [String] = ProcessInfo.processInfo.arguments) -> AutomationsDemoMode? {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        guard let index = arguments.firstIndex(of: "-automations-demo"),
              index + 1 < arguments.count else { return nil }
        return AutomationsDemoMode(rawValue: arguments[index + 1])
        #else
        return nil
        #endif
    }
}

#if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
private enum AutomationsSampleData {
    static let agents: [BridgeAgent] = [
        BridgeAgent(id: "assistant", name: "Assistant", nameKo: "개인 비서"),
        BridgeAgent(id: "alpha", name: "Alpha Assistant", nameKo: "알파 비서"),
        BridgeAgent(id: "beta", name: "Beta Assistant", nameKo: "베타 비서")
    ]

    static func automations(now: Date = Date()) -> [BridgeAutomation] {
        let nextMorningDate = AutomationDateFormat.nextDate(
            for: .daily,
            hour: 9,
            minute: 0,
            weekdays: [],
            dayOfMonth: 1,
            customExpr: "",
            now: now
        ) ?? now.addingTimeInterval(3600 * 14)
        let nextMorning = AutomationDateFormat.rfc3339KST(from: nextMorningDate)
        let nextCheck = AutomationDateFormat.rfc3339KST(from: now.addingTimeInterval(60 * 5))
        let pastRun = AutomationDateFormat.rfc3339KST(from: now.addingTimeInterval(-3600 * 2))
        return [
            BridgeAutomation(
                id: "demo-rtn-1",
                name: "매일 아침 일정 브리핑",
                agentID: "assistant",
                triggerKind: .time,
                scheduleLabel: "매일 09:00",
                paused: false,
                nextDueAt: nextMorning,
                lastRunStatus: "input_enqueued",
                lastRunAt: pastRun,
                oneShot: false,
                schedule: "0 9 * * *",
                description: "오늘 캘린더 일정과 놓치면 안 되는 알림을 3줄로 정리해 줘.",
                inFlight: false
            ),
            BridgeAutomation(
                id: "demo-rtn-2",
                name: "iOS 릴리스 빌드 감시",
                agentID: "alpha",
                triggerKind: .build,
                scheduleLabel: "5분마다 확인",
                paused: false,
                nextDueAt: nextCheck,
                lastRunStatus: nil,
                lastRunAt: nil,
                oneShot: true,
                schedule: "@every 5m",
                description: "GitHub Actions 빌드가 끝나면 테스트 통과 여부와 실패 원인을 바로 알려 줘.",
                inFlight: true
            ),
            BridgeAutomation(
                id: "demo-rtn-3",
                name: "공지 페이지 변경 감시",
                agentID: "beta",
                triggerKind: .web,
                scheduleLabel: "15분마다 확인",
                paused: false,
                nextDueAt: nextCheck,
                lastRunStatus: nil,
                lastRunAt: nil,
                oneShot: true,
                schedule: "@every 15m",
                description: "릴리스 노트 페이지 내용이 바뀌면 추가된 항목만 요약해 줘.",
                inFlight: false
            ),
            BridgeAutomation(
                id: "demo-rtn-4",
                name: "결제 승인 메일 알림",
                agentID: "assistant",
                triggerKind: .mail,
                scheduleLabel: "5분마다 확인",
                paused: true,
                nextDueAt: nil,
                lastRunStatus: nil,
                lastRunAt: nil,
                oneShot: true,
                schedule: "@every 5m",
                description: "보낸이에 카드사가 포함된 메일이 도착하면 금액과 가맹점을 알려 줘.",
                inFlight: false
            ),
            BridgeAutomation(
                id: "demo-rtn-5",
                name: "만료된 공지 확인",
                agentID: "beta",
                triggerKind: .web,
                scheduleLabel: "15분마다 확인",
                paused: true,
                pauseReason: "expired",
                nextDueAt: nil,
                lastRunStatus: nil,
                lastRunAt: pastRun,
                oneShot: true,
                schedule: "@every 15m",
                description: "공지 페이지에 결과 문구가 올라오면 알려 줘.",
                inFlight: false
            ),
            BridgeAutomation(
                id: "demo-rtn-6",
                name: "배포 결과 확인",
                agentID: "alpha",
                triggerKind: .time,
                scheduleLabel: "1회 예약",
                paused: true,
                pauseReason: "completed",
                lastRunStatus: "input_enqueued",
                lastRunAt: pastRun,
                oneShot: true,
                description: "배포가 끝났는지 확인하고 결과를 알려 줘."
            )
        ]
    }
}

private actor AutomationSampleBridge {
    static let client: BridgeClient = {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bridge = AutomationSampleBridge()
        return BridgeClient(store: BridgeLocalStore(directory: directory), keyStore: InMemoryBridgeKeyStore(), transport: {
            try await bridge.respond(to: $0)
        })
    }()

    private var items = AutomationsSampleData.automations()
    private var ready: Set<String> = []

    private func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        guard let url = request.url else { throw BridgeError.invalidURL }
        let encoder = JSONEncoder()
        let data: Data
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/mobile/v1/agents"):
            struct Grant: Encodable {
                let grant_version = "sample"
                let expires_in = 3600
                let agent_details = AutomationsSampleData.agents
                let agents = AutomationsSampleData.agents.map(\.id)
            }
            data = try encoder.encode(Grant())
        case ("GET", "/api/mobile/v1/automations"):
            struct ListBody: Encodable {
                let automations: [BridgeAutomation]
                let capabilities = ["file_watch": true]
            }
            for (index, item) in items.enumerated() where ready.contains(item.id) && !item.paused {
                items[index] = BridgeAutomation(
                    id: item.id, name: item.name, agentID: item.agentID, triggerKind: item.triggerKind,
                    scheduleLabel: item.scheduleLabel, paused: item.oneShot,
                    pauseReason: item.oneShot ? "completed" : nil, nextDueAt: item.oneShot ? nil : item.nextDueAt,
                    lastRunStatus: "succeeded", lastRunAt: AutomationDateFormat.rfc3339KST(from: Date()),
                    oneShot: item.oneShot, schedule: item.schedule, description: item.description
                )
                ready.remove(item.id)
            }
            data = try encoder.encode(ListBody(automations: items))
        case ("POST", "/api/mobile/v1/automations"):
            struct Draft: Decodable {
                let agent_id, prompt: String
                let trigger_kind: BridgeAutomationTriggerKind
                let name, schedule, next_due_at, check_interval: String?
                let one_shot: Bool?
            }
            let draft = try JSONDecoder().decode(Draft.self, from: request.httpBody ?? Data())
            let item = BridgeAutomation(
                id: UUID().uuidString, name: draft.name ?? draft.prompt, agentID: draft.agent_id,
                triggerKind: draft.trigger_kind, scheduleLabel: draft.schedule ?? draft.check_interval ?? "1회 예약",
                paused: false, nextDueAt: draft.next_due_at, oneShot: draft.one_shot ?? true,
                schedule: draft.schedule, description: draft.prompt
            )
            items.insert(item, at: 0)
            ready.insert(item.id)
            data = try encoder.encode(["automation": item])
        default:
            guard let index = items.firstIndex(where: { url.pathComponents.contains($0.id) }) else {
                throw BridgeError.invalidInput
            }
            let item = items[index]
            let path = "/api/mobile/v1/automations/\(item.id)"
            switch (request.httpMethod, url.path) {
            case ("POST", path + "/pause"), ("POST", path + "/resume"):
                items[index] = item.withPaused(url.lastPathComponent == "pause")
                ready.insert(item.id)
                data = try encoder.encode(["automation": items[index]])
            case ("DELETE", path):
                items.remove(at: index)
                ready.remove(item.id)
                data = Data("{}".utf8)
            default:
                throw BridgeError.invalidInput
            }
        }
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
#endif

private extension BridgeAutomation {
    var isExpired: Bool {
        guard let reason = pauseReason?.lowercased() else { return false }
        return reason.contains("expir")
    }

    var isCompleted: Bool {
        if let reason = pauseReason?.lowercased() {
            if reason.contains("complet")
                || reason.contains("done")
                || reason.contains("finish")
                || reason.contains("one_shot")
                || reason.contains("trigger")
                || reason.contains("fired") {
                return true
            }
        }
        guard oneShot, !inFlight, nextDueAt == nil, let status = lastRunStatus?.lowercased() else {
            return false
        }
        return status == "succeeded" || status == "completed" || status == "done" || status == "ok"
    }

    var isEnded: Bool {
        isExpired || isCompleted
    }

    var displayTitle: String {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty { return cleanName }
        if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return String(desc.prefix(48))
        }
        return id
    }

    var copyablePrompt: String {
        if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return desc
        }
        return displayTitle
    }

    func withPaused(_ newPaused: Bool) -> BridgeAutomation {
        BridgeAutomation(
            id: id,
            name: name,
            agentID: agentID,
            triggerKind: triggerKind,
            scheduleLabel: scheduleLabel,
            paused: newPaused,
            pauseReason: newPaused ? pauseReason : nil,
            nextDueAt: nextDueAt,
            lastRunStatus: lastRunStatus,
            lastRunAt: lastRunAt,
            oneShot: oneShot,
            schedule: schedule,
            description: description,
            inFlight: inFlight
        )
    }
}

private enum AutomationsErrorBanner: Equatable {
    case key(LocalizedStringKey)
    case verbatim(String)
}

private struct PendingDeletion: Identifiable, Equatable {
    let automation: BridgeAutomation
    let originalIndex: Int

    var id: String { automation.id }
}

private struct StarterTemplate: Identifiable {
    let id: String
    let titleKey: LocalizedStringKey
    let subtitleKey: LocalizedStringKey
    let triggerKind: BridgeAutomationTriggerKind
    let preset: AutomationQuickPreset
}

struct AutomationsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let client: BridgeClient

    @State private var automations: [BridgeAutomation] = []
    @State private var selectedAgentID: String?
    @State private var fileWatchSupported = false
    @State private var isLoading = false
    @State private var isOffline = false
    @State private var errorBanner: AutomationsErrorBanner?
    @State private var togglingIDs: Set<String> = []
    @State private var inFlightDeleteIDs: Set<String> = []
    @State private var showingTriggerSheet = false
    @State private var pendingEditorDraft: AutomationDraftModel?
    @State private var activeEditorDraft: AutomationDraftModel?
    @State private var detailAutomation: BridgeAutomation?
    @State private var pendingDeletion: PendingDeletion?
    @State private var pendingDeleteTask: Task<Void, Never>?
    @State private var copiedToastVisible = false
    @State private var copiedToastTask: Task<Void, Never>?
    @State private var showsEnded = false

    init(client: BridgeClient = .shared) {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        self.client = AutomationsDemoMode.current() == nil ? client : AutomationSampleBridge.client
        #else
        self.client = client
        #endif
    }

    private var agents: [BridgeAgent] { client.store.state.access.agents }
    private var isPaired: Bool { client.store.state.access.grantVersion != nil }

    private var canWrite: Bool {
        isPaired && !isOffline
    }

    private var hiddenIDs: Set<String> {
        inFlightDeleteIDs.union(pendingDeletion.map { [$0.id] } ?? [])
    }

    private var ongoingAutomations: [BridgeAutomation] {
        automations.filter { !$0.isEnded }
    }

    private var endedAutomations: [BridgeAutomation] {
        automations.filter(\.isEnded)
    }

    private var availableTriggers: [BridgeAutomationTriggerKind] {
        fileWatchSupported ? BridgeAutomationTriggerKind.allCases : BridgeAutomationTriggerKind.builtinTriggers
    }

    private var defaultAgentID: String {
        if let selectedAgentID, agents.contains(where: { $0.id == selectedAgentID }) {
            return selectedAgentID
        }
        return agents.first?.id ?? ""
    }

    private var starterTemplates: [StarterTemplate] {
        let isKorean = locale.language.languageCode?.identifier == "ko"
        return [
            StarterTemplate(
                id: "morning-brief",
                titleKey: "autoTemplateMorningTitle",
                subtitleKey: "autoTemplateMorningSubtitle",
                triggerKind: .time,
                preset: AutomationQuickPreset(
                    id: "template-morning",
                    triggerKind: .time,
                    timeMode: .recurring,
                    repeatMode: .daily,
                    hour: 9,
                    minute: 0,
                    title: isKorean ? "매일 아침 브리핑" : "Daily morning briefing",
                    prompt: isKorean
                        ? "오늘 일정과 놓치면 안 되는 알림을 짧게 정리해 줘."
                        : "Summarize today's schedule and important alerts briefly."
                )
            ),
            StarterTemplate(
                id: "web-watch",
                titleKey: "autoTemplateWebTitle",
                subtitleKey: "autoTemplateWebSubtitle",
                triggerKind: .web,
                preset: AutomationQuickPreset(
                    id: "template-web",
                    triggerKind: .web,
                    checkInterval: .fifteenMinutes,
                    webCondition: .changed,
                    title: isKorean ? "웹 페이지 변경 알림" : "Web page change alert",
                    prompt: isKorean
                        ? "페이지 내용이 바뀌면 바뀐 부분만 짧게 알려 줘."
                        : "Tell me briefly what changed on the page."
                )
            ),
            StarterTemplate(
                id: "mail-watch",
                titleKey: "autoTemplateMailTitle",
                subtitleKey: "autoTemplateMailSubtitle",
                triggerKind: .mail,
                preset: AutomationQuickPreset(
                    id: "template-mail",
                    triggerKind: .mail,
                    checkInterval: .fiveMinutes,
                    title: isKorean ? "중요 메일 도착 알림" : "Important mail alert",
                    prompt: isKorean
                        ? "조건에 맞는 새 메일이 오면 보낸이와 핵심 내용을 알려 줘."
                        : "When a matching email arrives, share the sender and key details."
                )
            )
        ]
    }

    var body: some View {
        Group {
            if !isPaired && automations.isEmpty && !isLoading {
                unpairedView
            } else {
                contentList
            }
        }
        .animation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion), value: isPaired)
        .navigationTitle(AutomationsDemoMode.current() == .sample ? "autoSampleTitle" : "autoTitle")
        .navigationBarTitleDisplayMode(dynamicTypeSize.isAccessibilitySize ? .inline : .automatic)
        .toolbar {
            if isPaired {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await reload() }
                    } label: {
                        if isLoading {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                    .disabled(isLoading)
                    .tint(.primary)
                    .accessibilityLabel("autoRefresh")
                    .accessibilityIdentifier("automationsRefresh")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomOverlay
        }
        .sheet(isPresented: $showingTriggerSheet, onDismiss: {
            if let draft = pendingEditorDraft {
                pendingEditorDraft = nil
                activeEditorDraft = draft
            }
        }) {
            AutomationTriggerSheet(availableTriggers: availableTriggers) { kind, preset in
                pendingEditorDraft = AutomationDraftModel(
                    triggerKind: kind,
                    agentID: defaultAgentID,
                    preset: preset
                )
            }
        }
        .sheet(item: $activeEditorDraft) { draft in
            AutomationEditorSheet(
                draft: draft,
                agents: agents,
                availableTriggers: availableTriggers
            ) { payload in
                try await createAutomation(payload)
            }
        }
        .sheet(item: $detailAutomation) { item in
            AutomationDetailSheet(
                automation: item,
                agentName: agentDisplayName(for: item.agentID),
                canWrite: canWrite,
                isToggling: togglingIDs.contains(item.id),
                onToggle: { nextPaused in
                    toggleAutomation(item, toPaused: nextPaused)
                },
                onCopy: {
                    copyPrompt(item)
                },
                onRequestDelete: {
                    detailAutomation = nil
                    stageUndoableDelete(item)
                }
            )
        }
        .task {
            await loadInitialState()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { flushPendingDeletionImmediately() }
        }
        .onDisappear {
            flushPendingDeletionImmediately()
        }
    }

    private var unpairedView: some View {
        ContentUnavailableView {
            Label("autoUnpairedTitle", systemImage: "link.badge.plus")
        } description: {
            Text("autoUnpairedBody")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var contentList: some View {
        List {
            if isOffline {
                Section {
                    offlineBannerRow
                }
                .listRowBackground(Color.orange.opacity(0.12))
            }

            if let errorBanner {
                Section {
                    errorBannerRow(errorBanner)
                }
                .listRowBackground(Color.red.opacity(0.10))
            }

            if ongoingAutomations.isEmpty && !isLoading {
                Section {
                    ContentUnavailableView {
                        Label("autoEmptyTitle", systemImage: "calendar.badge.clock")
                    } description: {
                        Text("autoEmptyBody")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }

                if canWrite {
                    Section("autoTemplatesHeader") {
                        ForEach(starterTemplates) { template in
                            starterTemplateRow(template)
                        }
                    }
                }
            } else {
                Section {
                    ForEach(ongoingAutomations) { automation in
                        automationRow(automation)
                    }
                }
            }

            if !endedAutomations.isEmpty {
                Section {
                    Button {
                        withAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) { showsEnded.toggle() }
                    } label: {
                        HStack {
                            Text("autoEndedSection \(endedAutomations.count)")
                                .foregroundStyle(.secondaryText)
                            Spacer(minLength: 8)
                            Image(systemName: showsEnded ? "chevron.down" : "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(showsEnded ? Text("card.expanded") : Text("card.collapsed"))
                    .accessibilityIdentifier("automationsEnded")
                    if showsEnded {
                        ForEach(endedAutomations) { automation in
                            automationRow(automation)
                        }
                    }
                }
            }

            if isPaired && dynamicTypeSize.isAccessibilitySize {
                Section {
                    createAutomationButton
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await reload()
        }
        .modifier(ReadableColumn())
        .onChange(of: showsEnded) {
            AppHaptics.shared.selectionChanged()
        }
    }

    private func automationRow(_ automation: BridgeAutomation) -> some View {
        AutomationRowView(
            automation: automation,
            agentName: agentDisplayName(for: automation.agentID),
            canWrite: canWrite,
            isToggling: togglingIDs.contains(automation.id),
            onTap: {
                detailAutomation = automation
            },
            onToggle: { nextPaused in
                toggleAutomation(automation, toPaused: nextPaused)
            },
            onCopy: {
                copyPrompt(automation)
            },
            onDeleteRequest: {
                stageUndoableDelete(automation)
            }
        )
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canWrite {
                Button(role: .destructive) {
                    stageUndoableDelete(automation)
                } label: {
                    Label("autoDelete", systemImage: "trash")
                }
                .accessibilityIdentifier("swipeDelete-\(automation.id)")

                if !automation.isEnded {
                    Button {
                        toggleAutomation(automation, toPaused: !automation.paused)
                    } label: {
                        Label(
                            automation.paused ? "autoResume" : "autoPause",
                            systemImage: automation.paused ? "play.circle" : "pause.circle"
                        )
                    }
                    .tint(automation.paused ? .activeFill : .warningFill)
                    .accessibilityIdentifier("swipeToggle-\(automation.id)")
                }
            }
        }
    }

    private var offlineBannerRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(.warningText)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("autoOfflineBanner")
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("retry") {
                    Task { await reload() }
                }
                .font(.footnote.weight(.semibold))
                .accessibilityIdentifier("automationsOfflineRetry")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("automationsOfflineBanner")
    }

    private func errorBannerRow(_ banner: AutomationsErrorBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.dangerText)
                .accessibilityHidden(true)

            switch banner {
            case .key(let key):
                Text(key)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .verbatim(let text):
                Text(verbatim: text)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                withAnimation(AppMotion.resolve(AppMotion.dismiss, reduceMotion: reduceMotion)) {
                    errorBanner = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondaryText)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -4)
            .accessibilityLabel("autoDismissError")
            .accessibilityIdentifier("automationsDismissError")
        }
        .accessibilityIdentifier("automationsErrorBanner")
    }

    private func starterTemplateRow(_ template: StarterTemplate) -> some View {
        Button {
            AppHaptics.shared.deckOpened()
            activeEditorDraft = AutomationDraftModel(
                triggerKind: template.triggerKind,
                agentID: defaultAgentID,
                preset: template.preset
            )
        } label: {
            HStack(spacing: 12) {
                Image(systemName: template.triggerKind.iconName())
                    .font(.body)
                    .foregroundStyle(.secondaryText)
                    .frame(width: 26, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(template.titleKey)
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text(template.subtitleKey)
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TouchTargetButtonStyle(.plain))
        .accessibilityIdentifier("starterTemplate-\(template.id)")
    }

    private var createAutomationButton: some View {
        Button {
            AppHaptics.shared.deckOpened()
            showingTriggerSheet = true
        } label: {
            Label { Text("autoCreateButton") } icon: {
                Image(systemName: "plus").foregroundStyle(canWrite ? .white : .secondary)
            }
            .font(.headline)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(.accentFill)
        .buttonBorderShape(.roundedRectangle(radius: 14))
        .disabled(!canWrite)
        .accessibilityIdentifier("automationsCreateButton")
    }

    @ViewBuilder
    private var bottomOverlay: some View {
        let showsPinnedCreate = isPaired && !dynamicTypeSize.isAccessibilitySize
        if copiedToastVisible || pendingDeletion != nil || showsPinnedCreate {
            VStack(spacing: 10) {
                if copiedToastVisible {
                    Text("autoCopiedToast")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }

                if let pending = pendingDeletion {
                    AdaptiveAccessibilityStack(horizontalAlignment: .center, verticalAlignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("autoUndoPending \(pending.automation.displayTitle)")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            Text("autoUndoHint")
                                .font(.caption)
                                .foregroundStyle(.secondaryText)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button("autoUndoButton") {
                            cancelPendingDeletion()
                        }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(TouchTargetButtonStyle(.borderedProminent))
                        .tint(.activeFill)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("automationsUndoDelete")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                    .padding(.horizontal, 16)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }

                if showsPinnedCreate {
                    createAutomationButton
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 10)
                }
            }
            .frame(maxWidth: ReadableColumn.maxWidth)
            .frame(maxWidth: .infinity)
            .background(
                LinearGradient(
                    colors: [
                        Color(uiColor: .systemGroupedBackground).opacity(0),
                        Color(uiColor: .systemGroupedBackground).opacity(0.95),
                        Color(uiColor: .systemGroupedBackground)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .bottom)
            )
        }
    }

    private func agentDisplayName(for agentID: String) -> String {
        if let agent = agents.first(where: { $0.id == agentID }) {
            return agent.title(locale)
        }
        return agentID
    }

    private func loadInitialState() async {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        if AutomationsDemoMode.current() != nil {
            try? await client.store.update {
                $0.bridgeURL = "https://sample.invalid"
                $0.grantVersion = "sample"
                $0.agents = AutomationsSampleData.agents
            }
        }
        #endif
        let snapshot = await client.cachedSnapshot()
        selectedAgentID = snapshot.selectedAgentID
        automations = snapshot.automations.filter { !hiddenIDs.contains($0.id) }
        fileWatchSupported = snapshot.fileWatchSupported
        if isPaired {
            await refreshRemote(force: false)
        }
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        switch AutomationsDemoMode.current() {
        case .triggerSheet: showingTriggerSheet = true
        case .editor: activeEditorDraft = AutomationDraftModel(triggerKind: .time, agentID: defaultAgentID)
        default: break
        }
        #endif
    }

    private func reload() async {
        if let accepted = await refreshRemote(force: true) {
            AppHaptics.shared.finished(accepted)
        }
    }

    @discardableResult
    private func refreshRemote(force: Bool) async -> Bool? {
        isLoading = true
        defer { isLoading = false }
        do {
            async let fetchedAutomations = client.fetchAutomations()
            async let fetchedAgents = client.loadSharedAgents(force: force)
            let (list, _) = try await (fetchedAutomations, fetchedAgents)
            let updatedSnapshot = await client.cachedSnapshot()
            let filtered = list.filter { !hiddenIDs.contains($0.id) }
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                automations = filtered
                fileWatchSupported = updatedSnapshot.fileWatchSupported
                isOffline = false
                errorBanner = nil
            }
            return true
        } catch is CancellationError {
            return nil
        } catch let urlError as URLError where urlError.code == .cancelled {
            return nil
        } catch let bridgeError as BridgeError {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                switch bridgeError {
                case .notPaired:
                    isOffline = false
                case .unauthorized:
                    isOffline = false
                    errorBanner = .key("autoUnauthorized")
                case .timedOut, .unreachable:
                    isOffline = true
                case .rateLimited:
                    isOffline = false
                    errorBanner = .key("autoRateLimited")
                case .serverRejected(_, let message):
                    isOffline = false
                    if let message, !message.isEmpty {
                        errorBanner = .verbatim(message)
                    } else {
                        errorBanner = .key("autoLoadFailed")
                    }
                default:
                    isOffline = false
                    errorBanner = .key("autoLoadFailed")
                }
            }
            return false
        } catch is URLError {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                isOffline = true
            }
            return false
        } catch {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                isOffline = false
                errorBanner = .key("autoLoadFailed")
            }
            return false
        }
    }

    private func createAutomation(_ draft: BridgeAutomationDraft) async throws -> BridgeAutomation {
        let created = try await client.createAutomation(draft)
        withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
            automations.removeAll { $0.id == created.id }
            automations.insert(created, at: 0)
            errorBanner = nil
        }
        return created
    }

    private func toggleAutomation(_ item: BridgeAutomation, toPaused: Bool) {
        guard canWrite, !item.isEnded, !togglingIDs.contains(item.id) else { return }
        guard let index = automations.firstIndex(where: { $0.id == item.id }) else { return }

        let previous = automations[index]
        togglingIDs.insert(item.id)
        AppHaptics.shared.gestureModeChanged()
        withAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) {
            automations[index] = previous.withPaused(toPaused)
            if detailAutomation?.id == item.id {
                detailAutomation = previous.withPaused(toPaused)
            }
            errorBanner = nil
        }

        Task { @MainActor in
            defer { togglingIDs.remove(item.id) }
            do {
                let updated = toPaused
                    ? try await client.pauseAutomation(id: item.id)
                    : try await client.resumeAutomation(id: item.id)
                withAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) {
                    if let currentIdx = automations.firstIndex(where: { $0.id == updated.id }) {
                        automations[currentIdx] = updated
                    }
                    if detailAutomation?.id == updated.id {
                        detailAutomation = updated
                    }
                }
                AppHaptics.shared.replySent()
            } catch is CancellationError {
                rollbackToggle(previous: previous, bridgeError: nil)
            } catch let urlError as URLError where urlError.code == .cancelled {
                rollbackToggle(previous: previous, bridgeError: nil)
            } catch let bridgeError as BridgeError {
                rollbackToggle(previous: previous, bridgeError: bridgeError)
            } catch is URLError {
                rollbackToggle(previous: previous, bridgeError: .unreachable)
            } catch {
                rollbackToggle(previous: previous, bridgeError: .serverRejected(status: 0, message: nil))
            }
        }
    }

    private func rollbackToggle(previous: BridgeAutomation, bridgeError: BridgeError?) {
        if bridgeError != nil { AppHaptics.shared.replyFailed() }
        withAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) {
            if let currentIdx = automations.firstIndex(where: { $0.id == previous.id }) {
                automations[currentIdx] = previous
            }
            if detailAutomation?.id == previous.id {
                detailAutomation = previous
            }
            guard let bridgeError else { return }
            switch bridgeError {
            case .unauthorized:
                errorBanner = .key("autoUnauthorized")
            case .rateLimited:
                errorBanner = .key("autoRateLimited")
            case .notFound:
                errorBanner = .key("autoNotFound")
            case .timedOut, .unreachable:
                isOffline = true
                errorBanner = .key("autoToggleFailed")
            case .serverRejected(_, let message):
                if let message, !message.isEmpty {
                    errorBanner = .verbatim(message)
                } else {
                    errorBanner = .key("autoToggleFailed")
                }
            default:
                errorBanner = .key("autoToggleFailed")
            }
        }
    }

    private func stageUndoableDelete(_ item: BridgeAutomation) {
        guard canWrite else { return }
        flushPendingDeletionImmediately()
        guard let index = automations.firstIndex(where: { $0.id == item.id }) else { return }

        AppHaptics.shared.gestureModeChanged()
        let staged = PendingDeletion(automation: item, originalIndex: index)
        withAnimation(AppMotion.resolve(AppMotion.dismiss, reduceMotion: reduceMotion)) {
            automations.remove(at: index)
            pendingDeletion = staged
            errorBanner = nil
        }

        pendingDeleteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, pendingDeletion?.id == staged.id else { return }
            flushPendingDeletionImmediately()
        }
    }

    private func cancelPendingDeletion() {
        guard let staged = pendingDeletion else { return }
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        AppHaptics.shared.undo()
        withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
            automations.removeAll { $0.id == staged.automation.id }
            let safeIndex = min(staged.originalIndex, automations.count)
            automations.insert(staged.automation, at: safeIndex)
            pendingDeletion = nil
        }
    }

    private func flushPendingDeletionImmediately() {
        guard let staged = pendingDeletion else { return }
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        withAnimation(AppMotion.resolve(AppMotion.dismiss, reduceMotion: reduceMotion)) {
            pendingDeletion = nil
        }
        inFlightDeleteIDs.insert(staged.id)
        let task = AppBackgroundTask("DeleteAutomation")
        Task { @MainActor in
            defer {
                task.end()
                inFlightDeleteIDs.remove(staged.id)
            }
            await finalizePendingDeletion(staged)
        }
    }

    private func finalizePendingDeletion(_ staged: PendingDeletion) async {
        do {
            try await client.deleteAutomation(id: staged.automation.id)
            AppHaptics.shared.replySent()
        } catch let bridgeError as BridgeError {
            restoreAfterDeleteFailure(staged: staged, bridgeError: bridgeError)
        } catch is URLError {
            restoreAfterDeleteFailure(staged: staged, bridgeError: .unreachable)
        } catch {
            restoreAfterDeleteFailure(staged: staged, bridgeError: .serverRejected(status: 0, message: nil))
        }
    }

    private func restoreAfterDeleteFailure(staged: PendingDeletion, bridgeError: BridgeError) {
        AppHaptics.shared.replyFailed()
        withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
            automations.removeAll { $0.id == staged.automation.id }
            let safeIndex = min(staged.originalIndex, automations.count)
            automations.insert(staged.automation, at: safeIndex)
            switch bridgeError {
            case .unauthorized:
                errorBanner = .key("autoUnauthorized")
            case .rateLimited:
                errorBanner = .key("autoRateLimited")
            case .timedOut, .unreachable:
                isOffline = true
                errorBanner = .key("autoDeleteFailed")
            case .serverRejected(_, let message):
                if let message, !message.isEmpty {
                    errorBanner = .verbatim(message)
                } else {
                    errorBanner = .key("autoDeleteFailed")
                }
            default:
                errorBanner = .key("autoDeleteFailed")
            }
        }
    }

    private func copyPrompt(_ item: BridgeAutomation) {
        #if canImport(UIKit)
        UIPasteboard.general.string = item.copyablePrompt
        #endif
        AppHaptics.shared.replySent()
        copiedToastTask?.cancel()
        withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
            copiedToastVisible = true
        }
        copiedToastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(AppMotion.resolve(AppMotion.dismiss, reduceMotion: reduceMotion)) {
                copiedToastVisible = false
            }
        }
    }
}

private struct AutomationRowView: View {
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let automation: BridgeAutomation
    let agentName: String
    let canWrite: Bool
    let isToggling: Bool
    let onTap: () -> Void
    let onToggle: (Bool) -> Void
    let onCopy: () -> Void
    let onDeleteRequest: () -> Void

    private var isDimmed: Bool {
        automation.paused || automation.isEnded
    }

    var body: some View {
        AdaptiveAccessibilityStack(horizontalAlignment: .center, verticalAlignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            Button(action: onTap) {
                HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color(uiColor: .tertiarySystemFill))
                            .frame(width: 30, height: 30)
                        Image(systemName: automation.triggerKind.iconName(oneShot: automation.oneShot))
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(isDimmed ? Color(uiColor: .tertiaryLabel) : .secondaryText)
                    }
                    .padding(.top, dynamicTypeSize.isAccessibilitySize ? 4 : 0)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: automation.displayTitle)
                            .font(.body.weight(.medium))
                            .foregroundStyle(isDimmed ? .secondaryText : .primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        metadataLine
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TouchTargetButtonStyle(.plain))

            if dynamicTypeSize.isAccessibilitySize {
                HStack {
                    Spacer(minLength: 0)
                    trailingAccessory
                }
            } else {
                trailingAccessory
            }
        }
        .contextMenu {
            menuActions
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("automationRow-\(automation.id)")
    }

    @ViewBuilder
    private var trailingAccessory: some View {
        if automation.inFlight {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
        } else if automation.isEnded {
            HStack(spacing: 6) {
                Text(automation.isExpired ? "autoExpired" : "autoCompleted")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondaryText)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        } else {
            Toggle(
                isOn: Binding(
                    get: { !automation.paused },
                    set: { isActive in onToggle(!isActive) }
                )
            ) {
                Text(verbatim: automation.displayTitle)
            }
            .labelsHidden()
            .fixedSize()
            .disabled(!canWrite || isToggling)
            .accessibilityLabel(Text(verbatim: automation.displayTitle))
            .accessibilityValue(automation.paused ? Text("autoPaused") : Text("autoActive"))
            .accessibilityIdentifier("automationToggle-\(automation.id)")
        }
    }

    @ViewBuilder
    private var metadataLine: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(agentName) · \(automation.scheduleLabel)")
                .font(.caption)
                .foregroundStyle(.secondaryText)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)

            if automation.inFlight {
                Text("autoRunning")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.activeText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if automation.isExpired || automation.isCompleted {
                if let lastRun = AutomationDateFormat.displayKST(automation.lastRunAt, locale: locale) {
                    Text(verbatim: lastRun)
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if automation.paused {
                Text("autoPaused")
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let nextDisplay = AutomationDateFormat.displayKST(automation.nextDueAt, locale: locale) {
                Text("autoNextRun \(nextDisplay)")
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var menuActions: some View {
        Button("autoViewDetails", systemImage: "info.circle", action: onTap)
        if !automation.isEnded && canWrite {
            Button(
                automation.paused ? "autoResume" : "autoPause",
                systemImage: automation.paused ? "play.circle" : "pause.circle"
            ) {
                onToggle(!automation.paused)
            }
        }
        Button("autoCopyPrompt", systemImage: "doc.on.doc", action: onCopy)
        if canWrite {
            Divider()
            Button("autoDelete", systemImage: "trash", role: .destructive, action: onDeleteRequest)
        }
    }
}

private struct AutomationDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    let automation: BridgeAutomation
    let agentName: String
    let canWrite: Bool
    let isToggling: Bool
    let onToggle: (Bool) -> Void
    let onCopy: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("autoEditorAgent", value: agentName)
                    LabeledContent("autoDetailTrigger", value: automation.triggerKind.localizedTitle(locale))
                    LabeledContent("autoDetailSchedule", value: automation.scheduleLabel)
                        .monospacedDigit()

                    if automation.inFlight {
                        LabeledContent("autoDetailStatus") {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("autoRunning").foregroundStyle(.activeText)
                            }
                        }
                    } else if automation.isExpired {
                        LabeledContent("autoDetailStatus") {
                            Text("autoExpired").foregroundStyle(.secondaryText)
                        }
                    } else if automation.isCompleted {
                        LabeledContent("autoDetailStatus") {
                            Text("autoCompleted").foregroundStyle(.successText)
                        }
                    } else {
                        Toggle(
                            "autoDetailStatus",
                            isOn: Binding(
                                get: { !automation.paused },
                                set: { isActive in onToggle(!isActive) }
                            )
                        )
                        .disabled(!canWrite || isToggling)
                    }

                    if let next = AutomationDateFormat.displayKST(automation.nextDueAt, locale: locale) {
                        LabeledContent("autoDetailNextRun", value: next)
                            .monospacedDigit()
                    }
                    if let last = AutomationDateFormat.displayKST(automation.lastRunAt, locale: locale) {
                        LabeledContent("autoDetailLastRun", value: last)
                            .monospacedDigit()
                    }
                    if let status = automation.lastRunStatus, !status.isEmpty {
                        LabeledContent("autoDetailLastStatus") {
                            switch status {
                            case "succeeded": Text("autoResultSucceeded")
                            case "input_enqueued": Text("autoResultSent")
                            case "stopped": Text("autoResultStopped")
                            case "expired": Text("autoExpired")
                            default: Text(verbatim: status)
                            }
                        }
                    }
                }

                Section("autoDetailPrompt") {
                    Text(verbatim: automation.copyablePrompt)
                        .font(.body)
                        .textSelection(.enabled)

                    Button("autoCopyPrompt", systemImage: "doc.on.doc", action: onCopy)
                }

                if canWrite {
                    Section {
                        Button(AutomationsDemoMode.current() == .sample ? "autoSampleDelete" : "autoDelete",
                               systemImage: "trash", role: .destructive, action: onRequestDelete)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(automation.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }.tint(.primary)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
