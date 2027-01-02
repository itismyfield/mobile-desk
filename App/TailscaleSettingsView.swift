#if canImport(SwiftUI)
import SwiftUI
#if canImport(NetworkExtension)
import NetworkExtension
#endif
#if canImport(QuickLook)
import QuickLook
#endif

struct TailscaleSettingsView: View {
    var onMacPeerAuthorized: ((TailscalePeer) -> Void)? = nil

    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if canImport(NetworkExtension)
    @State private var manager: NETunnelProviderManager?
    @State private var vpnStatus: NEVPNStatus = .disconnected
    #endif
    @State private var status: TunnelStatus?
    @State private var proxySync = TunnelProxyStatusSync()
    @State private var proxyStatusRefreshTask: Task<Void, Never>?
    @State private var isEnrolled = false
    @State private var networkPath: NetworkPathKind = .other
    #if canImport(Network)
    @State private var pathMonitor: SystemNetworkPathMonitor?
    @State private var pathMonitorTask: Task<Void, Never>?
    #endif
    @State private var proxyNotice: String?
    @State private var proxyError: String?
    @State private var pendingTogglePeerIP: String?
    @State private var respondingBridgeIPs: Set<String> = []
    @State private var probingBridgePeers = false
    @State private var showingOtherComputers = false
    @State private var probeTask: Task<Void, Never>?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var errorCode: DiagnosticErrorCode?
    @State private var noticeMessage: String?
    @State private var tailscaleWatch: Task<Void, Never>?
    @State private var isShown = false
    #if DEBUG
    @State private var demoApplied = false
    #endif
    private enum TaildropDeleteTarget {
        case staged(TaildropFile)
        case saved(SavedTaildropFile)

        var filename: String {
            switch self {
            case .staged(let file): file.filename
            case .saved(let file): file.filename
            }
        }
    }

    @State private var taildrop: TaildropStatus?
    @State private var savedFiles: [SavedTaildropFile] = []
    @State private var previewFileURL: URL?
    @State private var taildropBusy = false
    @State private var taildropError: String?
    @State private var fileToDelete: TaildropDeleteTarget?
    private let inbox = TaildropInbox.documents

    private var isKorean: Bool {
        locale.language.languageCode?.identifier == "ko"
    }

    private func t(_ en: String, _ ko: String) -> String {
        isKorean ? ko : en
    }

    var body: some View {
        List {
            Section(t("Connection", "연결 상태")) {
                LabeledContent(t("VPN Status", "VPN 상태"), value: vpnStatusLabel)
                LabeledContent(t("Tailscale State", "Tailscale 상태"), value: tailscaleStateLabel)
                LabeledContent(t("Device Name", "기기 이름"), value: selfNameLabel)
                LabeledContent(t("Tailscale IPs", "Tailscale IP"), value: ipListLabel)
                    .monospacedDigit()
                LabeledContent(t("Peers", "피어 수"), value: peersLabel)
                    .monospacedDigit()
                LabeledContent(t("Local Control", "로컬 제어 경로"), value: localReadyLabel)
                LabeledContent(t("Extension Memory", "확장 메모리"), value: memoryLabel)
                    .monospacedDigit()
            }
            if status?.subnetConflict == true {
                Section {
                    DiagnosticIssueView(
                        code: .vpnSubnetConflict,
                        snapshot: vpnSnapshot(for: .vpnSubnetConflict),
                        summaryText: t(
                            "Subnet conflict with local control route (10.7.0.1/2).",
                            "로컬 제어 경로(10.7.0.1/2)와 서브넷 충돌이 발생했습니다."
                        ),
                        identifierPrefix: "subnetConflict."
                    )
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
            }
            if let noticeMessage {
                Section {
                    Label(noticeMessage, systemImage: "info.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.warningText)
                }
            }
            if let errorMessage {
                Section {
                    let resolvedCode = errorCode ?? .vpnOperationFailed
                    DiagnosticIssueView(
                        code: resolvedCode,
                        snapshot: vpnSnapshot(for: resolvedCode),
                        summaryText: errorMessage
                    )
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
            }
            Section {
                let signInDisabled = busy || status?.state == "Running"
                Button {
                    Task { await press(signIn) }
                } label: {
                    actionLabel(t("Sign in to Tailscale", "Tailscale 로그인"), systemImage: "person.badge.key", disabled: signInDisabled)
                }
                .disabled(signInDisabled)
                .accessibilityIdentifier("tailscaleSignInButton")

                let signOutDisabled = busy || !isConnected
                Button(role: .destructive) {
                    Task { await press(signOut) }
                } label: {
                    actionLabel(t("Sign out of Tailscale", "Tailscale 로그아웃"), systemImage: "rectangle.portrait.and.arrow.right", destructive: true, disabled: signOutDisabled)
                }
                .disabled(signOutDisabled)
                .accessibilityIdentifier("tailscaleSignOutButton")
            } header: {
                Text(t("Account", "계정"))
            } footer: {
                Text(t(
                    "Your sign-in stays saved across VPN and device restarts. Signing out disconnects this device from Tailscale.",
                    "VPN이나 기기를 다시 켜도 로그인이 유지됩니다. 로그아웃하면 이 기기의 Tailscale 연결이 해제됩니다."
                ))
            }
            Section(t("VPN Control", "VPN 제어")) {
                let startDisabled = busy || isConnected
                Button {
                    Task { await press(startVPN) }
                } label: {
                    actionLabel(t("Start VPN", "VPN 시작"), systemImage: "play.fill", disabled: startDisabled)
                }
                .disabled(startDisabled)
                .accessibilityIdentifier("tailscaleStartVPNButton")

                let stopDisabled = busy || !canStopVPN
                Button(role: .destructive) {
                    Task { await press(stopVPN) }
                } label: {
                    actionLabel(t("Stop VPN", "VPN 중지"), systemImage: "stop.fill", destructive: true, disabled: stopDisabled)
                }
                .disabled(stopDisabled)
                .accessibilityIdentifier("tailscaleStopVPNButton")

                Button {
                    Task { await press(refresh) }
                } label: {
                    actionLabel(t("Refresh", "새로고침"), systemImage: "arrow.clockwise", disabled: busy)
                }
                .disabled(busy)
                .accessibilityIdentifier("tailscaleRefreshButton")
            }
            taildropSection
            Section {
                relayStatusRow

                if let lastLinkEnd = proxyStatus?.linkEnds.first {
                    LabeledContent(
                        t("Last Disconnect", "마지막 끊김"),
                        value: lastLinkEnd.formattedSummary(isKorean: isKorean)
                    )
                    .accessibilityIdentifier("proxyLastLinkEndValue")
                }

                if isConnected && proxyStatus?.controlPaused == true {
                    Button {
                        Task { await resumeMacControl() }
                    } label: {
                        actionLabel(
                            AppStrings.text("tailscaleRelayResumeButton", defaultValue: "Resume Mac Control"),
                            systemImage: "play.fill",
                            disabled: busy
                        )
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("proxyResumeControlButton")
                }
                if isConnected && isEnrolled && proxyStatus?.innerConnected != true {
                    Button {
                        Task {
                            await openProxyInner()
                            AppHaptics.shared.finished(proxyError == nil)
                        }
                    } label: {
                        actionLabel(
                            AppStrings.text("tailscaleRelayOpenLinkButton", defaultValue: "Open Control Link"),
                            systemImage: "bolt.horizontal.fill",
                            disabled: busy
                        )
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("proxyOpenInnerButton")
                }

                if !isConnected {
                    Text(t("Turn on VPN to pick a Mac.", "VPN을 켜면 허용할 Mac을 고를 수 있습니다."))
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                        .accessibilityIdentifier("proxyMacPeersVPNHint")
                } else if isCheckingTailscale && peerPartition.primary.isEmpty && peerPartition.others.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(AppStrings.text(
                            "tailscaleMacsChecking",
                            defaultValue: "Checking for Macs on this Tailscale network…"
                        ))
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("proxyMacPeersChecking")
                } else if peerPartition.primary.isEmpty && peerPartition.others.isEmpty {
                    Text(t("No Macs found on this Tailscale network.", "이 Tailscale 네트워크에서 Mac을 찾지 못했습니다."))
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                        .accessibilityIdentifier("proxyMacPeersEmpty")
                } else {
                    if peerPartition.primary.isEmpty {
                        if probingBridgePeers {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(t("Checking Macs running Mobile Desk…", "Mobile Desk 브리지 응답 확인 중…"))
                                    .font(.footnote)
                                    .foregroundStyle(.secondaryText)
                            }
                            .accessibilityIdentifier("proxyMacPeersProbing")
                        } else {
                            Text(t("No Macs are responding on Mobile Desk Bridge right now.", "지금 응답하는 Mobile Desk Mac이 없습니다."))
                                .font(.footnote)
                                .foregroundStyle(.secondaryText)
                                .accessibilityIdentifier("proxyMacPeersNoResponder")
                        }
                    } else {
                        ForEach(peerPartition.primary) { peer in
                            macPeerRow(peer)
                        }
                    }

                    if !peerPartition.others.isEmpty {
                        DisclosureGroup(isExpanded: $showingOtherComputers) {
                            ForEach(peerPartition.others) { peer in
                                macPeerRow(peer)
                            }
                        } label: {
                            HStack {
                                Text(t("Other Computers", "다른 컴퓨터"))
                                    .foregroundStyle(.secondaryText)
                                Spacer()
                                Text(verbatim: "\(peerPartition.others.count)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondaryText)
                                    .monospacedDigit()
                            }
                        }
                        .accessibilityIdentifier("proxyOtherComputersDisclosure")
                    }
                }

                if let listenError = proxyStatus?.listenError, !listenError.isEmpty {
                    Text(t(
                        "Relay listener error (port \(proxyStatus?.listenPort ?? 49202)): \(listenError)",
                        "중계 리스너 오류(포트 \(proxyStatus?.listenPort ?? 49202)): \(listenError)"
                    ))
                    .font(.footnote)
                    .foregroundStyle(.dangerText)
                    .accessibilityIdentifier("proxyListenError")
                }
                if let proxyNotice {
                    Text(proxyNotice)
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                        .accessibilityIdentifier("proxyNoticeMessage")
                }
                if let proxyError {
                    Text(proxyError)
                        .font(.footnote)
                        .foregroundStyle(.dangerText)
                        .accessibilityIdentifier("proxyErrorMessage")
                }
            } header: {
                Text(t("Remote Control Relay", "원격 조작 중계"))
            } footer: {
                Text(t(
                    "Tap a Mac to open a 10-minute key claim window. Tap again to revoke access right away.",
                    "Mac을 누르면 10분 동안 이 기기에 연결할 수 있게 열립니다. 다시 누르면 허용이 바로 해제됩니다."
                ))
            }
        }
        .navigationTitle(Text(verbatim: "Mobile Desk VPN"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isShown = true
            #if DEBUG
            if applyRelayDemoIfRequested() { return }
            #endif
            startNetworkPathMonitor()
            #if os(iOS) && canImport(NetworkExtension)
            let connections = TunnelVPNStatus.connections()
            await refresh()
            for await _ in connections where !busy {
                await refresh()
            }
            #else
            await refresh()
            #endif
        }
        .task {
            for await paused in TunnelIPC.macControlPauseChanges() {
                proxySync.applyPauseChange(paused)
                proxyStatusRefreshTask?.cancel()
                proxyStatusRefreshTask = Task {
                    await refreshProxyStatus()
                }
            }
        }
        .onDisappear {
            isShown = false
            cancelTailscaleWatch()
            cancelBridgePeerProbing()
            proxyStatusRefreshTask?.cancel()
            proxyStatusRefreshTask = nil
            stopNetworkPathMonitor()
        }
        .onChange(of: phase) {
            if phase == .active {
                Task { await refresh() }
            }
        }
    }

    private var taildropSection: some View {
        let stagedFiles = isConnected ? (taildrop?.files ?? []) : []
        let totalReceived = stagedFiles.count + savedFiles.count
        return Section {
            if !isConnected {
                Text(t("Turn on VPN to change file receiving.", "VPN을 켜면 파일 받기 설정을 바꿀 수 있습니다."))
                    .font(.footnote)
                    .foregroundStyle(.secondaryText)
                    .accessibilityIdentifier("taildropVPNHint")
            } else if let taildrop {
                Toggle(t("Receive Files", "파일 받기"), isOn: Binding(
                    get: { taildrop.enabled },
                    set: { enabled in Task { await setTaildropEnabled(enabled) } }
                ))
                .disabled(taildropBusy)
                .accessibilityIdentifier("taildropReceiveToggle")
                if taildrop.receiving > 0 {
                    LabeledContent(t("Receiving Now", "받는 중"), value: fileCountLabel(taildrop.receiving))
                        .monospacedDigit()
                }
            } else {
                Text(t(
                    "Could not load file receiving. Stop the VPN, then start it again.",
                    "파일 받기를 불러오지 못했습니다. VPN을 중지한 뒤 다시 시작하세요."
                ))
                .font(.footnote)
                .foregroundStyle(.secondaryText)
                .accessibilityIdentifier("taildropUnavailable")
            }
            if isConnected && taildrop != nil || !savedFiles.isEmpty {
                LabeledContent(
                    t("Received Files", "받은 파일"),
                    value: fileCountLabel(totalReceived)
                )
                .monospacedDigit()
                .accessibilityIdentifier("taildropReceivedFiles")
            }
            ForEach(savedFiles) { file in
                savedTaildropFileRow(file)
            }
            ForEach(stagedFiles) { file in
                taildropFileRow(file)
            }
            if let taildropError {
                Text(taildropError)
                    .font(.footnote)
                    .foregroundStyle(.dangerText)
                    .accessibilityIdentifier("taildropErrorMessage")
            }
        } header: {
            Text(verbatim: "Taildrop")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(t(
                    "While the VPN is on, devices on your Tailscale account or allowed by its admin can send files here. Turning this off only declines new files.",
                    "VPN이 켜져 있으면 같은 Tailscale 계정의 기기나 관리자가 허용한 기기에서 파일을 보낼 수 있습니다. 꺼도 이미 받은 파일은 남습니다."
                ))
                Text(inbox.isAvailable
                    ? AppStrings.text(
                        "taildropAvailableFooter",
                        defaultValue: "Received files are saved to Mobile Desk › Taildrop in the Files app. Tap a file here to open or share it."
                    )
                    : t(
                        "This build can receive and store files, but cannot open them yet.",
                        "이 빌드는 파일을 받아 보관하지만 아직 열 수는 없습니다."
                    ))
            }
        }
        #if canImport(QuickLook)
        .quickLookPreview($previewFileURL)
        #endif
        .confirmationDialog(
            t("Delete “\(fileToDelete?.filename ?? "")”?", "‘\(fileToDelete?.filename ?? "")’ 파일을 삭제할까요?"),
            isPresented: Binding(get: { fileToDelete != nil }, set: { if !$0 { fileToDelete = nil } }),
            titleVisibility: .visible,
            presenting: fileToDelete
        ) { target in
            Button(t("Delete File", "파일 삭제"), role: .destructive) {
                Task { await deleteTaildropTarget(target) }
            }
        } message: { _ in
            Text(t("You can’t undo this.", "삭제한 파일은 되살릴 수 없습니다."))
        }
    }

    private func savedTaildropFileRow(_ file: SavedTaildropFile) -> some View {
        HStack(spacing: 0) {
            Button {
                previewFileURL = file.url
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: file.filename)
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .truncationMode(.middle)
                    Text(verbatim: savedTaildropFileDetail(file))
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(TouchTargetButtonStyle(.plain))
            .accessibilityLabel(AppStrings.format(
                "taildropOpenFileAccessibility",
                defaultValue: "Open %@",
                file.filename
            ))
            ShareLink(item: file.url) {
                Image(systemName: "square.and.arrow.up")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(AppStrings.format(
                "taildropShareFileAccessibility",
                defaultValue: "Share %@",
                file.filename
            ))
            Button(role: .destructive) {
                fileToDelete = .saved(file)
            } label: {
                Image(systemName: "trash")
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(taildropBusy)
            .accessibilityLabel(t("Delete \(file.filename)", "\(file.filename) 삭제"))
        }
        .accessibilityIdentifier("taildropSavedFileRow.\(file.id)")
    }

    private func savedTaildropFileDetail(_ file: SavedTaildropFile) -> String {
        file.size.formatted(.byteCount(style: .file).locale(locale))
    }

    private func taildropFileRow(_ file: TaildropFile) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: file.filename)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                Text(verbatim: taildropFileDetail(file))
                    .font(.footnote)
                    .foregroundStyle(.secondaryText)
            }
            Spacer()
            Button(role: .destructive) {
                fileToDelete = .staged(file)
            } label: {
                Image(systemName: "trash")
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(taildropBusy)
            .accessibilityLabel(t("Delete \(file.filename)", "\(file.filename) 삭제"))
        }
        .accessibilityIdentifier("taildropFileRow.\(file.id)")
    }

    private func taildropFileDetail(_ file: TaildropFile) -> String {
        let size = file.size.formatted(.byteCount(style: .file).locale(locale))
        return file.sender.isEmpty ? size : "\(size) · \(file.sender)"
    }

    private func fileCountLabel(_ count: Int) -> String {
        if count == 0 { return t("None", "없음") }
        return t(count == 1 ? "1 file" : "\(count) files", "\(count)개")
    }

    private func actionLabel(_ title: String, systemImage: String, destructive: Bool = false, disabled: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(title)
        }
        .foregroundStyle(disabled ? Color.secondary.opacity(0.5) : (destructive ? Color.dangerText : Color.accentText))
    }

    private var isConnected: Bool {
        #if canImport(NetworkExtension)
        vpnStatus == .connected
        #else
        false
        #endif
    }

    private var isCheckingTailscale: Bool {
        isConnected && status?.isWaitingForTailscale != false
    }

    private var canStopVPN: Bool {
        #if canImport(NetworkExtension)
        vpnStatus == .connected || vpnStatus == .connecting || vpnStatus == .reasserting
            || manager?.isOnDemandEnabled == true
        #else
        false
        #endif
    }

    private var vpnStatusLabel: String {
        #if canImport(NetworkExtension)
        switch vpnStatus {
        case .connected: return t("Connected", "연결됨")
        case .connecting: return t("Connecting", "연결 중")
        case .reasserting: return t("Reconnecting", "재연결 중")
        case .disconnecting: return t("Disconnecting", "연결 해제 중")
        case .disconnected: return t("Disconnected", "연결 안 됨")
        case .invalid: return t("Not Configured", "미설정")
        @unknown default: return t("Unknown", "알 수 없음")
        }
        #else
        return t("Unavailable", "사용 불가")
        #endif
    }

    private var tailscaleStateLabel: String {
        let state = status?.state ?? ""
        if isCheckingTailscale && (state.isEmpty || state == "NoState") {
            return AppStrings.text("tailscaleStateChecking", defaultValue: "Checking…")
        }
        guard !state.isEmpty else {
            return t("Not Running", "미실행")
        }
        switch state {
        case "Running": return t("Connected", "연결됨")
        case "NeedsLogin": return t("Sign-in required", "로그인 필요")
        case "Starting": return t("Starting", "시작 중")
        case "Stopped": return t("Stopped", "중지됨")
        default: return state
        }
    }

    private var selfNameLabel: String {
        guard let name = status?.selfName, !name.isEmpty else { return "—" }
        return name
    }

    private var ipListLabel: String {
        guard let ips = status?.tailscaleIPs, !ips.isEmpty else { return "—" }
        return ips.joined(separator: ", ")
    }

    private var peersLabel: String {
        guard let count = status?.peers, count > 0 || !isCheckingTailscale else { return "—" }
        return "\(count)"
    }

    private var localReadyLabel: String {
        guard let status else { return "—" }
        if status.subnetConflict {
            return t("Subnet Conflict", "서브넷 충돌")
        }
        return status.ready ? t("Ready", "준비됨") : t("Unavailable", "준비 안 됨")
    }

    private var memoryLabel: String {
        guard let footprint = status?.footprint else { return "—" }
        let mb = Double(footprint) / 1_048_576
        return String(format: "%.1f MB", mb)
    }

    private func macPeerRow(_ peer: TailscalePeer) -> some View {
        let enabled = isPeerEnabled(peer.ip)
        let rowBusy = busy || pendingTogglePeerIP != nil
        return Button {
            Task { await toggleMacPeer(peer) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: peer.isMac ? "laptopcomputer" : "desktopcomputer")
                    .frame(width: 24)
                    .foregroundStyle(enabled ? Color.accentText : Color.secondaryText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: peer.name)
                        .font(enabled ? .title3.weight(.semibold) : .body)
                        .foregroundStyle(.primary)
                    Text(peerStateLabel(for: peer))
                        .font(enabled ? .subheadline.weight(.medium) : .footnote)
                        .foregroundStyle(peerStateColor(for: peer))
                }
                Spacer()
                if pendingTogglePeerIP == peer.ip {
                    ProgressView()
                } else {
                    Image(systemName: enabled ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(enabled ? Color.accentText : Color.secondary.opacity(0.6))
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, enabled ? 4 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(TouchTargetButtonStyle(.plain))
        .disabled(rowBusy)
        .accessibilityIdentifier("proxyMacPeerRow.\(peer.ip)")
    }

    private var keepingPeerIPs: Set<String> {
        var keeping = Set(proxyStatus?.authorizedMacIPs ?? [])
        let nowEpoch = Int64(Date().timeIntervalSince1970)
        if let pending = proxyStatus?.pendingClaimIPs {
            for (ip, expiry) in pending where expiry > nowEpoch {
                keeping.insert(ip)
            }
        }
        return keeping
    }

    private var peerPartition: TailscalePeerPartition {
        TailscalePeer.partitionMacPeers(
            status?.peerList ?? [],
            respondingIPs: respondingBridgeIPs,
            keepingIPs: keepingPeerIPs
        )
    }

    private var proxyStatus: TunnelProxyStatus? {
        proxySync.status
    }

    private var relayState: TunnelProxyRelayState {
        TunnelProxyRelayState.resolve(
            vpnConnected: isConnected,
            isEnrolled: isEnrolled,
            proxyStatus: proxyStatus,
            needsAirplaneMode: networkPath == .cellularOnly
        )
    }

    private var relayStatusValue: String {
        switch relayState {
        case .listenerError:
            AppStrings.text("tailscaleRelayStatusListenerError", defaultValue: "Relay error")
        case .enrollmentRequired:
            AppStrings.text("tailscaleRelayStatusEnrollmentRequired", defaultValue: "Enrollment required")
        case .vpnOff, .linkNotOpen:
            AppStrings.text("tailscaleRelayStatusNotOpen", defaultValue: "Link not open yet")
        case .paused:
            AppStrings.text("tailscaleRelayStatusPaused", defaultValue: "Mac control paused")
        case .ready:
            AppStrings.text("tailscaleRelayStatusReady", defaultValue: "Mac control ready")
        }
    }

    private var relayStatusDetail: String {
        switch relayState {
        case .listenerError:
            AppStrings.text(
                "tailscaleRelayDetailListenerError",
                defaultValue: "Macs can’t connect right now. Stop the VPN and start it again."
            )
        case .enrollmentRequired:
            AppStrings.text(
                "tailscaleRelayDetailEnrollmentRequired",
                defaultValue: "Enroll this device in Settings before a Mac can control it."
            )
        case .vpnOff:
            AppStrings.text(
                "tailscaleRelayDetailVPNOff",
                defaultValue: "Turn on Mobile Desk VPN above so allowed Macs can control this device."
            )
        case .paused:
            AppStrings.text(
                "tailscaleRelayDetailPaused",
                defaultValue: "Allowed Macs can’t control this device right now. Resume Mac Control below to allow it again."
            )
        case .ready:
            AppStrings.text(
                "tailscaleRelayDetailReady",
                defaultValue: "Allowed Macs can control this device now."
            )
        case .linkNotOpen(needsAirplaneMode: true):
            AppStrings.text(
                "tailscaleRelayDetailNotOpenAirplane",
                defaultValue: "Macs can’t control this device yet. Turn Airplane Mode on briefly, then off."
            )
        case .linkNotOpen(needsAirplaneMode: false):
            AppStrings.text(
                "tailscaleRelayDetailNotOpenWiFi",
                defaultValue: "Macs can’t control this device yet. Open the control link below to try again."
            )
        }
    }

    private var relayStatusColor: Color {
        switch relayState {
        case .ready: .successText
        case .paused, .linkNotOpen(needsAirplaneMode: true): .warningText
        case .listenerError: .dangerText
        case .enrollmentRequired, .vpnOff, .linkNotOpen(needsAirplaneMode: false): .secondaryText
        }
    }

    private var relayStatusRow: some View {
        let needsAirplane = relayState == .linkNotOpen(needsAirplaneMode: true)
        return VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                Text(AppStrings.text("tailscaleRelayStatusTitle", defaultValue: "Status"))
                Text(verbatim: relayStatusValue)
                    .foregroundStyle(relayStatusColor)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                LabeledContent {
                    Text(verbatim: relayStatusValue)
                        .foregroundStyle(relayStatusColor)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                } label: {
                    Text(AppStrings.text("tailscaleRelayStatusTitle", defaultValue: "Status"))
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if needsAirplane {
                    Image(systemName: "airplane")
                        .accessibilityHidden(true)
                }
                Text(verbatim: relayStatusDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote)
            .foregroundStyle(needsAirplane ? Color.warningText : Color.secondaryText)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("proxyRelayStatusValue")
    }

    private func activePendingExpiry(for ip: String) -> Int64? {
        guard let expiry = proxyStatus?.pendingClaimIPs[ip] else { return nil }
        let nowEpoch = Int64(Date().timeIntervalSince1970)
        return expiry > nowEpoch ? expiry : nil
    }

    private func isPeerEnabled(_ ip: String) -> Bool {
        (proxyStatus?.authorizedMacIPs.contains(ip) == true) || (activePendingExpiry(for: ip) != nil)
    }

    private func peerStateLabel(for peer: TailscalePeer) -> String {
        if let expiry = activePendingExpiry(for: peer.ip) {
            let nowEpoch = Int64(Date().timeIntervalSince1970)
            let remainingMinutes = max(1, Int((expiry - nowEpoch + 59) / 60))
            return t("Waiting for key claim · \(remainingMinutes)m", "키 전달 대기 중 · \(remainingMinutes)분")
        }
        if proxyStatus?.authorizedMacIPs.contains(peer.ip) == true {
            if proxyStatus?.controlPaused == true {
                return AppStrings.text("tailscalePeerAllowedPaused", defaultValue: "Allowed · Paused")
            }
            if proxyStatus?.innerConnected != true {
                return AppStrings.text("tailscalePeerAllowedNotOpen", defaultValue: "Allowed · Link not open")
            }
            return t("Ready to control", "조작할 수 있음")
        }
        if proxyStatus?.clientAttached == true && proxyStatus?.attachedPeerIP == peer.ip {
            return t("Ready to control", "조작할 수 있음")
        }
        return t("Off", "꺼짐")
    }

    private func peerStateColor(for peer: TailscalePeer) -> Color {
        if activePendingExpiry(for: peer.ip) != nil {
            return .warningText
        }
        if proxyStatus?.authorizedMacIPs.contains(peer.ip) == true {
            if proxyStatus?.controlPaused == true {
                return .warningText
            }
            if proxyStatus?.innerConnected != true {
                return .secondaryText
            }
            if proxyStatus?.clientAttached == true && proxyStatus?.attachedPeerIP == peer.ip {
                return .successText
            }
            return .accentText
        }
        if proxyStatus?.clientAttached == true && proxyStatus?.attachedPeerIP == peer.ip {
            return .successText
        }
        return .secondaryText
    }

    private func cancelBridgePeerProbing() {
        probeTask?.cancel()
        probeTask = nil
        probingBridgePeers = false
    }

    #if canImport(NetworkExtension)
    private func show(_ current: TunnelStatus) {
        status = current
        if tailscaleWatch == nil || !current.isWaitingForTailscale {
            startBridgePeerProbing(peers: current.peerList)
        }
        watchTailscale()
    }
    #endif

    private func startBridgePeerProbing(peers: [TailscalePeer]) {
        cancelBridgePeerProbing()
        let candidates = TailscalePeer.filterMacPeers(peers)
            .filter(\.online)
            .map { BridgeProbePeer(ip: $0.ip, dnsName: $0.dnsName) }
        guard !candidates.isEmpty else {
            respondingBridgeIPs = []
            probingBridgePeers = false
            return
        }
        probingBridgePeers = true
        probeTask = Task {
            let responders = await BridgeClient.probeBridgeResponders(peers: candidates, timeout: 1.5)
            guard !Task.isCancelled else { return }
            respondingBridgeIPs = responders
            probingBridgePeers = false
        }
    }

    private func startNetworkPathMonitor() {
        #if canImport(Network)
        guard pathMonitorTask == nil else { return }
        let monitor = SystemNetworkPathMonitor()
        pathMonitor = monitor
        pathMonitorTask = Task {
            networkPath = await monitor.currentPath()
            for await kind in monitor.updates() {
                if Task.isCancelled { break }
                networkPath = kind
            }
        }
        #endif
    }

    private func stopNetworkPathMonitor() {
        #if canImport(Network)
        pathMonitorTask?.cancel()
        pathMonitorTask = nil
        pathMonitor = nil
        #endif
    }

    private func vpnSnapshot(for code: DiagnosticErrorCode) -> DiagnosticSnapshot {
        #if canImport(NetworkExtension)
        let state = DiagnosticSnapshot.VPNStateLabel(vpnStatus)
        #else
        let state = DiagnosticSnapshot.VPNStateLabel.unknown
        #endif
        return DiagnosticSnapshot.forTailscaleVPN(
            errorCode: code,
            vpnState: state,
            tunnelStatus: status
        )
    }

    private func describe(_ error: Error, saving: Bool = false) -> String {
        if let routeError = error as? ControlRouteError {
            switch routeError {
            case .subnetConflict:
                return t("Local network conflicts with 10.7.0.1/2.", "로컬 네트워크가 10.7.0.1/2와 충돌합니다.")
            case .tunnelUnavailable:
                return t("Tunnel extension is unavailable.", "터널 확장을 사용할 수 없습니다.")
            default:
                return t("VPN operation failed.", "VPN 작업에 실패했습니다.")
            }
        }
        #if canImport(NetworkExtension)
        if let vpnError = error as? NEVPNError {
            switch vpnError.code {
            case .configurationReadWriteFailed:
                if saving {
                    return t("VPN permission was not allowed. Try again and tap Allow.", "VPN 구성이 허용되지 않았습니다. 다시 눌러 허용하세요.")
                }
                return t("Could not load the VPN configuration. Refresh and try again.", "VPN 구성을 불러오지 못했습니다. 새로고침한 뒤 다시 시도하세요.")
            case .configurationDisabled:
                return t("Mobile Desk VPN is turned off in iOS Settings › VPN.", "iOS 설정 › VPN에서 Mobile Desk VPN 구성이 꺼져 있습니다.")
            case .configurationInvalid, .configurationStale, .configurationUnknown:
                return t("Could not load the VPN configuration. Refresh and try again.", "VPN 구성을 불러오지 못했습니다. 새로고침한 뒤 다시 시도하세요.")
            case .connectionFailed:
                return t("Could not start the VPN connection. Check your network and try again.", "VPN 연결을 시작하지 못했습니다. 네트워크를 확인한 뒤 다시 시도하세요.")
            @unknown default:
                return t("VPN operation failed.", "VPN 작업에 실패했습니다.")
            }
        }
        #endif
        return error.localizedDescription
    }

    private func press(_ action: () async -> Void) async {
        await action()
        AppHaptics.shared.finished(errorMessage == nil)
    }

    private func refresh() async {
        #if DEBUG
        if applyRelayDemoIfRequested() { return }
        if ProcessInfo.processInfo.arguments.contains("-vpn-link-demo") {
            #if canImport(NetworkExtension)
            vpnStatus = .connected
            #endif
            isEnrolled = true
            let nowEpoch = Int64(Date().timeIntervalSince1970)
            proxySync.applyDirect(TunnelProxyStatus(
                innerConnected: true,
                innerUptimeSecs: 720,
                reconnectCount: 2,
                clientAttached: false,
                configured: true,
                listenPort: 49202,
                footprint: 12_500_000,
                peakFootprint: 15_000_000,
                linkEnds: [
                    TunnelLinkEndRecord(
                        reason: "vpn_stopped",
                        detail: "user",
                        openedAt: nowEpoch - 12_000,
                        endedAt: nowEpoch - 480,
                        lifetimeSecs: 11_520
                    )
                ]
            ))
            return
        }
        #endif
        isEnrolled = (try? ControlTrustStore.default.load()) != nil
        #if canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier() else {
            vpnStatus = .invalid
            status = nil
            proxySync.clear()
            taildrop = nil
            await reloadSavedFiles()
            errorMessage = t("Route extension not found in app bundle.", "앱 번들에서 터널 확장을 찾지 못했습니다.")
            errorCode = .vpnTunnelUnavailable
            return
        }
        do {
            let saved = try await TunnelIPC.existing(providerBundleIdentifier: id)
            manager = saved
            vpnStatus = saved?.connection.status ?? .disconnected
            if let saved, saved.connection.status == .connected {
                let ipc = TunnelIPC(manager: saved, ports: { _ in nil })
                let current = try await ipc.status()
                show(current)
                await loadTaildrop(ipc)
                let proxyToken = proxySync.beginFetch()
                let fetchedProxy: TunnelProxyStatus?
                if let synced = await TunnelProxyProvisioner.syncIfReady() {
                    fetchedProxy = synced
                } else {
                    fetchedProxy = try? await ipc.proxyStatus()
                }
                proxySync.applyFetched(fetchedProxy, startedAt: proxyToken)
                if !busy, saved.connection.status == .connected {
                    if TunnelIPC.shouldEnableOnDemand(tailscaleState: current.state) {
                        try? await TunnelIPC.setOnDemand(saved, enabled: true)
                    } else if current.state == "NeedsLogin" {
                        try? await TunnelIPC.setOnDemand(saved, enabled: false)
                    }
                }
            } else {
                status = nil
                proxySync.clear()
                taildrop = nil
                cancelBridgePeerProbing()
                respondingBridgeIPs = []
                await reloadSavedFiles()
            }
            errorMessage = nil
            errorCode = nil
        } catch {
            guard !Task.isCancelled else { return }
            status = nil
            taildrop = nil
            await reloadSavedFiles()
            errorMessage = describe(error)
            errorCode = DiagnosticErrorCode.forVPNError(error)
            watchTailscale()
        }
        #else
        await reloadSavedFiles()
        #endif
    }

    private func refreshProxyStatus() async {
        #if DEBUG
        if Self.relayDemoMode() != nil { return }
        #endif
        #if canImport(NetworkExtension)
        let token = proxySync.beginFetch()
        let active: NETunnelProviderManager?
        if let manager {
            active = manager
        } else if let id = TunnelIPC.providerBundleIdentifier() {
            active = try? await TunnelIPC.existing(providerBundleIdentifier: id)
            if let active { manager = active }
        } else {
            active = nil
        }
        guard !Task.isCancelled, let active, active.connection.status == .connected else { return }
        vpnStatus = .connected
        let ipc = TunnelIPC(manager: active, ports: { _ in nil })
        guard let latest = try? await ipc.proxyStatus(), !Task.isCancelled else { return }
        proxySync.applyFetched(latest, startedAt: token)
        #endif
    }

    private func resumeMacControl() async {
        busy = true
        defer { busy = false }
        proxyError = nil
        #if DEBUG
        if Self.relayDemoMode() != nil {
            TunnelIPC.notifyMacControlPauseChanged(false)
            AppHaptics.shared.finished(true)
            return
        }
        #endif
        do {
            proxySync.applyDirect(try await TunnelProxyProvisioner.resumeMacControl())
        } catch {
            proxyError = AppStrings.text(
                "tailscaleRelayResumeFailed",
                defaultValue: "Couldn’t resume Mac control. Try again."
            )
        }
        AppHaptics.shared.finished(proxyError == nil)
    }

    #if DEBUG
    private static func relayDemoMode() -> String? {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-vpn-relay-demo"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }

    @discardableResult
    private func applyRelayDemoIfRequested() -> Bool {
        guard let mode = Self.relayDemoMode() else { return false }
        if demoApplied { return true }
        demoApplied = true
        let samplePeer = TailscalePeer(
            id: "demo-mac",
            name: "MacBook-Lab",
            dnsName: "macbook-lab.tail.ts.net",
            ip: "100.64.0.10",
            os: "macOS",
            online: true
        )
        #if canImport(NetworkExtension)
        vpnStatus = mode == "vpn-off" ? .disconnected : .connected
        #endif
        isEnrolled = mode != "unenrolled"
        networkPath = mode == "cellular" ? .cellularOnly : .wifi
        errorMessage = nil
        errorCode = nil
        if mode == "vpn-off" {
            status = nil
            proxySync.clear()
            return true
        }
        status = TunnelStatus(
            state: "Running",
            selfName: "demo-device",
            tailscaleIPs: ["100.64.0.2"],
            peers: 1,
            peerList: [samplePeer],
            ready: true,
            armed: false,
            subnetConflict: false,
            txPackets: 0,
            rxPackets: 0,
            reflectedPackets: 0,
            footprint: 12_000_000,
            peakFootprint: 14_000_000
        )
        respondingBridgeIPs = [samplePeer.ip]
        let innerConnected = mode == "ready" || mode == "paused"
        let controlPaused = mode == "paused"
        proxySync.applyDirect(TunnelProxyStatus(
            innerConnected: innerConnected,
            innerUptimeSecs: innerConnected ? 180 : 0,
            reconnectCount: 0,
            controlPaused: controlPaused,
            clientAttached: false,
            configured: isEnrolled,
            listenPort: 49202,
            listenError: mode == "error" ? "bind failed" : nil,
            footprint: 12_000_000,
            peakFootprint: 14_000_000,
            authorizedMacIPs: [samplePeer.ip]
        ))
        return true
    }
    #endif

    private func reloadSavedFiles() async {
        let currentInbox = inbox
        savedFiles = await Task.detached(priority: .userInitiated) {
            currentInbox.savedFiles()
        }.value
    }

    #if canImport(NetworkExtension)
    private func loadTaildrop(_ ipc: TunnelIPC) async {
        taildrop = try? await ipc.collectReceivedFiles(into: inbox)
        await reloadSavedFiles()
        taildropError = nil
    }
    #endif

    private func setTaildropEnabled(_ enabled: Bool) async {
        await updateTaildrop(failure: t(
            "Could not change file receiving. Try again.",
            "파일 받기 설정을 바꾸지 못했습니다. 다시 시도하세요."
        )) { try await $0.setTaildropEnabled(enabled) }
    }

    private func deleteTaildropTarget(_ target: TaildropDeleteTarget) async {
        switch target {
        case .staged(let file):
            await deleteReceivedFile(file)
        case .saved(let file):
            await deleteSavedFile(file)
        }
    }

    private func deleteSavedFile(_ file: SavedTaildropFile) async {
        taildropError = nil
        do {
            if previewFileURL == file.url {
                previewFileURL = nil
            }
            try inbox.delete(file)
            AppHaptics.shared.replySent()
            await reloadSavedFiles()
        } catch {
            AppHaptics.shared.replyFailed()
            taildropError = AppStrings.text(
                "taildropDeleteFailed",
                defaultValue: "Couldn’t delete the file. Try again."
            )
        }
    }

    private func deleteReceivedFile(_ file: TaildropFile) async {
        await updateTaildrop(failure: AppStrings.text(
            "taildropDeleteFailed",
            defaultValue: "Couldn’t delete the file. Try again."
        )) { try await $0.clearReceivedFile(id: file.id) }
    }

    private func updateTaildrop(
        failure: String, _ update: (TunnelIPC) async throws -> TaildropStatus
    ) async {
        #if canImport(NetworkExtension)
        taildropBusy = true
        defer { taildropBusy = false }
        taildropError = nil
        do {
            guard let manager else { throw ControlRouteError.tunnelUnavailable }
            taildrop = try await update(TunnelIPC(manager: manager, ports: { _ in nil }))
            AppHaptics.shared.replySent()
        } catch {
            taildropError = failure
            AppHaptics.shared.replyFailed()
        }
        #endif
    }

    private func openProxyInner() async {
        busy = true
        defer { busy = false }
        proxyNotice = nil
        proxyError = nil
        do {
            proxySync.applyDirect(try await TunnelProxyProvisioner.openInnerNow())
            proxyNotice = AppStrings.text("tailscaleRelayOpenLinkSuccess", defaultValue: "Control link opened.")
        } catch {
            if networkPath == .cellularOnly {
                proxyError = t(
                    "Could not open the inner link. Turn Airplane Mode on briefly, then off.",
                    "기기 제어 연결을 열지 못했습니다. 비행기 모드를 잠깐 켰다 끄세요."
                )
            } else {
                proxyError = t(
                    "Could not open the inner link. Check Wi-Fi and try again.",
                    "기기 제어 연결을 열지 못했습니다. Wi-Fi 연결을 확인한 뒤 다시 누르세요."
                )
            }
        }
    }

    private func toggleMacPeer(_ peer: TailscalePeer) async {
        pendingTogglePeerIP = peer.ip
        defer { pendingTogglePeerIP = nil }
        proxyNotice = nil
        proxyError = nil
        let currentlyEnabled = isPeerEnabled(peer.ip)
        do {
            if currentlyEnabled {
                proxySync.applyDirect(try await TunnelProxyProvisioner.revokeMacPeer(ip: peer.ip))
                proxyNotice = t(
                    "Removed access for \(peer.name).",
                    "\(peer.name) 허용을 해제했습니다."
                )
            } else {
                let result = try await TunnelProxyProvisioner.authorizeMacPeer(peer)
                proxySync.applyDirect(result.status)
                onMacPeerAuthorized?(peer)
                proxyNotice = t(
                    "\(peer.name): ready to claim within 10 minutes.",
                    "\(peer.name) · 10분 안에 Mac에서 연결을 받을 수 있습니다."
                )
            }
            AppHaptics.shared.replySent()
        } catch {
            proxyError = t(
                "Could not update Mac access. Check VPN status and try again.",
                "Mac 허용 상태를 바꾸지 못했습니다. VPN 연결을 확인한 뒤 다시 누르세요."
            )
            AppHaptics.shared.replyFailed()
        }
    }

    #if canImport(NetworkExtension)
    private func ensureConnected() async throws -> NETunnelProviderManager {
        guard let id = TunnelIPC.providerBundleIdentifier() else {
            throw ControlRouteError.tunnelUnavailable
        }
        if let existing = try await TunnelIPC.existing(providerBundleIdentifier: id),
           existing.connection.status == .connected {
            manager = existing
            vpnStatus = .connected
            return existing
        }
        status = nil
        let started = try await TunnelIPC.start(providerBundleIdentifier: id)
        manager = started
        vpnStatus = started.connection.status
        let deadline = ContinuousClock.now + .seconds(10)
        while started.connection.status != .connected {
            guard ContinuousClock.now < deadline, started.connection.status != .invalid else {
                vpnStatus = started.connection.status
                throw ControlRouteError.tunnelUnavailable
            }
            try await Task.sleep(for: .milliseconds(200))
            vpnStatus = started.connection.status
        }
        return started
    }
    #endif

    private func cancelTailscaleWatch() {
        tailscaleWatch?.cancel()
        tailscaleWatch = nil
    }

    #if canImport(NetworkExtension)
    private func watchTailscale(throughLogin: Bool = false) {
        if throughLogin { cancelTailscaleWatch() }
        guard isShown, tailscaleWatch == nil, throughLogin || isCheckingTailscale else { return }
        tailscaleWatch = Task {
            repeat {
                guard let active = manager else { break }
                await TunnelIPC(manager: active, ports: { _ in nil }).waitForTailscale(
                    throughLogin: throughLogin,
                    isConnected: { active.connection.status == .connected },
                    update: show
                )
                guard !Task.isCancelled else { return }
                await refresh()
                guard !Task.isCancelled else { return }
            } while isCheckingTailscale
            tailscaleWatch = nil
        }
    }
    #endif

    private func startVPN() async {
        #if canImport(NetworkExtension)
        busy = true
        defer { busy = false }
        errorMessage = nil
        errorCode = nil
        noticeMessage = nil
        do {
            let active = try await ensureConnected()
            let ipc = TunnelIPC(manager: active, ports: { _ in nil })
            let current = try await ipc.status()
            show(current)
            await loadTaildrop(ipc)
            isEnrolled = (try? ControlTrustStore.default.load()) != nil
            let proxyToken = proxySync.beginFetch()
            let fetchedProxy: TunnelProxyStatus?
            if let synced = await TunnelProxyProvisioner.syncIfReady() {
                fetchedProxy = synced
            } else {
                fetchedProxy = try? await ipc.proxyStatus()
            }
            proxySync.applyFetched(fetchedProxy, startedAt: proxyToken)
            if let state = status?.state, TunnelIPC.shouldEnableOnDemand(tailscaleState: state) {
                try? await TunnelIPC.setOnDemand(active, enabled: true)
            }
        } catch {
            errorMessage = describe(error, saving: true)
            errorCode = DiagnosticErrorCode.forVPNError(error, saving: true)
            watchTailscale()
        }
        #endif
    }

    private func stopVPN() async {
        #if canImport(NetworkExtension)
        cancelTailscaleWatch()
        cancelBridgePeerProbing()
        respondingBridgeIPs = []
        busy = true
        defer { busy = false }
        errorMessage = nil
        errorCode = nil
        noticeMessage = nil
        do {
            if manager == nil, let id = TunnelIPC.providerBundleIdentifier() {
                manager = try await TunnelIPC.existing(providerBundleIdentifier: id)
            }
            guard let active = manager else {
                vpnStatus = .disconnected
                status = nil
                return
            }
            var onDemandError: Error?
            do {
                try await TunnelIPC.setOnDemand(active, enabled: false)
            } catch {
                onDemandError = error
            }
            active.connection.stopVPNTunnel()
            let deadline = ContinuousClock.now + .seconds(5)
            while active.connection.status != .disconnected && active.connection.status != .invalid {
                if ContinuousClock.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            vpnStatus = active.connection.status
            if vpnStatus != .connected {
                status = nil
                proxySync.clear()
                taildrop = nil
            }
            if let onDemandError {
                errorMessage = describe(onDemandError, saving: true)
                errorCode = DiagnosticErrorCode.forVPNError(onDemandError, saving: true)
            }
        } catch {
            errorMessage = describe(error)
            errorCode = DiagnosticErrorCode.forVPNError(error)
        }
        #endif
    }

    private func signIn() async {
        #if canImport(NetworkExtension)
        busy = true
        defer { busy = false }
        errorMessage = nil
        errorCode = nil
        noticeMessage = nil
        do {
            let active = try await ensureConnected()
            let ipc = TunnelIPC(manager: active, ports: { _ in nil })
            let initial = try await ipc.status()
            status = initial
            await loadTaildrop(ipc)
            if initial.state == "Running" {
                try? await TunnelIPC.setOnDemand(active, enabled: true)
                await refresh()
                return
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                let current = try await ipc.status()
                status = current
                if current.state == "Running" {
                    try? await TunnelIPC.setOnDemand(active, enabled: true)
                    await refresh()
                    return
                }
                if current.state == "NeedsLogin", let url = try await ipc.loginURL() {
                    openURL(url)
                    status = try? await ipc.status()
                    watchTailscale(throughLogin: true)
                    return
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            errorMessage = t("Timed out waiting for Tailscale login URL.", "Tailscale 로그인 URL 대기 시간이 초과되었습니다.")
            errorCode = .vpnLoginTimeout
            watchTailscale()
        } catch {
            errorMessage = describe(error, saving: true)
            errorCode = DiagnosticErrorCode.forVPNError(error, saving: true)
            watchTailscale()
        }
        #endif
    }

    private func signOut() async {
        #if canImport(NetworkExtension)
        cancelTailscaleWatch()
        cancelBridgePeerProbing()
        respondingBridgeIPs = []
        busy = true
        defer { busy = false }
        errorMessage = nil
        errorCode = nil
        noticeMessage = nil
        do {
            if manager == nil, let id = TunnelIPC.providerBundleIdentifier() {
                manager = try await TunnelIPC.existing(providerBundleIdentifier: id)
            }
            guard let active = manager, active.connection.status == .connected else {
                throw ControlRouteError.tunnelUnavailable
            }
            let ipc = TunnelIPC(manager: active, ports: { _ in nil })
            let serverConfirmed = try await ipc.logout()
            var onDemandError: Error?
            do {
                try await TunnelIPC.setOnDemand(active, enabled: false)
            } catch {
                onDemandError = error
            }
            status = try await ipc.status()
            if let onDemandError {
                errorMessage = describe(onDemandError, saving: true)
                errorCode = DiagnosticErrorCode.forVPNError(onDemandError, saving: true)
            } else if !serverConfirmed {
                noticeMessage = t(
                    "Signed out on this device, but the server could not be reached.",
                    "이 기기에서는 로그아웃됐지만 서버에는 반영되지 않았습니다."
                )
            }
        } catch {
            errorMessage = describe(error)
            errorCode = DiagnosticErrorCode.forVPNError(error)
        }
        #endif
    }
}
#endif
