#if os(iOS)
import SwiftUI

@MainActor
struct ControlEnrollmentView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var controller = ControlEnrollmentController()
    @State private var ddiManifestURL = DeviceImageSettings.loadManifestURL()
    @State private var ddiStatus: DeviceImageCacheStatus = .unconfigured
    @State private var ddiErrorKey: LocalizedStringKey?
    @FocusState private var editingManifestURL: Bool
    var embedded = false

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack {
                content
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("done") { dismiss() }.tint(.primary)
                        }
                    }
            }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                status
                ddiServer
                instructions
                cleanup
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("enrollmentTitle")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            controller.refreshStatus()
            refreshDDIStatus()
        }
        .onDisappear { controller.cancelEnrollment() }
        .onChange(of: controller.state) { old, new in
            guard old.inProgress else { return }
            switch new {
            case .completed: AppHaptics.shared.replySent()
            case .failed(let issue) where issue != .cancelled: AppHaptics.shared.replyFailed()
            default: break
            }
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 16) {
            badge
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("controlEnrollmentStatus")
            if case .failed(let issue) = controller.state {
                let code = DiagnosticErrorCode.forEnrollmentIssue(issue)
                DiagnosticIssueView(
                    code: code,
                    snapshot: DiagnosticSnapshot.forEnrollment(
                        errorCode: code,
                        enrollmentState: controller.state
                    )
                )
            }
            if controller.state.inProgress {
                Button(role: .cancel) {
                    controller.cancelEnrollment()
                    AppHaptics.shared.replySent()
                } label: {
                    Label("enrollmentCancel", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(TintedButtonStyle())
            } else {
                Button {
                    controller.startEnrollment()
                } label: {
                    Label("enrollmentStart", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentFill)
                .disabled(controller.busy)
                .accessibilityIdentifier("controlEnrollmentStart")
            }
            Button {
                controller.refreshStatus()
                reportStatus()
            } label: {
                Label("enrollmentRefresh", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(TintedButtonStyle())
            .disabled(controller.busy)
        }
        .controlSize(.large)
        .padding()
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var badge: some View {
        switch controller.state {
        case .idle(true), .completed:
            badge("enrollmentEnrolled", symbol: "checkmark.circle.fill", color: .successText)
        case .idle(false):
            badge("enrollmentMissing", symbol: "circle.dashed", color: .secondaryText)
        case .preparing:
            badge("enrollmentPreparing", symbol: "hourglass", color: .accentText)
        case .awaitingSettings:
            badge("enrollmentWaiting", symbol: "clock.fill", color: .accentText)
        case .failed(let issue):
            badge(issue.message, symbol: "exclamationmark.circle.fill", color: .dangerText)
        }
    }

    private func badge(_ title: LocalizedStringKey, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(color)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
    }

    private var ddiServer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ddiServerTitle").font(.headline).accessibilityAddTraits(.isHeader)
            Text("ddiServerHelp").font(.footnote).foregroundStyle(.secondaryText)
            Text(ddiStatus.titleKey)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ddiStatus.isFailure ? Color.dangerText : Color.secondaryText)
                .accessibilityIdentifier("ddiCacheStatus")
            if let guidance = ddiStatus.guidanceKey {
                Text(guidance)
                    .font(.footnote)
                    .foregroundStyle(.secondaryText)
                    .accessibilityIdentifier("ddiCacheGuidance")
            }
            TextField("ddiServerPlaceholder", text: $ddiManifestURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textFieldStyle(.roundedBorder)
                .focused($editingManifestURL)
                .background {
                    Color.clear
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .onTapGesture { editingManifestURL = true }
                }
                .accessibilityIdentifier("ddiManifestURLField")
            if let ddiErrorKey {
                Text(ddiErrorKey).font(.footnote).foregroundStyle(.dangerText)
            }
            Button(action: saveDDIManifestURL) {
                Label("profileSave", systemImage: "checkmark.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(TouchTargetButtonStyle(TintedButtonStyle()))
            .accessibilityIdentifier("ddiManifestURLSave")
            if ddiStatus.canClearCache {
                Button(role: .destructive, action: clearDDICache) {
                    Label("ddiCacheClear", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(TouchTargetButtonStyle(TintedButtonStyle()))
                .accessibilityIdentifier("ddiCacheClear")
            }
        }
        .padding()
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private func refreshDDIStatus() {
        ddiManifestURL = DeviceImageSettings.loadManifestURL()
        Task {
            ddiStatus = await DeviceImageCache.shared.status()
        }
    }

    private func saveDDIManifestURL() {
        Task {
            do {
                try await DeviceImageCache.shared.updateManifestURL(ddiManifestURL)
                ddiErrorKey = nil
                AppHaptics.shared.replySent()
                ddiStatus = await DeviceImageCache.shared.status()
                _ = await DeviceImageCache.shared.proactiveRefreshIfNeeded()
                ddiStatus = await DeviceImageCache.shared.status()
            } catch {
                ddiErrorKey = "ddiServerInvalidURL"
                AppHaptics.shared.replyFailed()
            }
        }
    }

    private func deleteEnrollment() {
        controller.deleteEnrollment()
        reportStatus()
    }

    private func reportStatus() {
        if case .failed = controller.state {
            AppHaptics.shared.replyFailed()
        } else {
            AppHaptics.shared.replySent()
        }
    }

    private func clearDDICache() {
        Task {
            do {
                try await DeviceImageCache.shared.clearCache()
                AppHaptics.shared.replySent()
            } catch {
                AppHaptics.shared.replyFailed()
            }
            ddiStatus = await DeviceImageCache.shared.status()
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("enrollmentSteps").font(.headline).accessibilityAddTraits(.isHeader)
            step(1, "enrollmentStepStart")
            step(2, "enrollmentStepSettings")
            step(3, "enrollmentStepPair")
            step(4, "enrollmentStepReturn")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: String(number))
                .font(.subheadline.bold())
                .foregroundStyle(Color.accentText)
                .frame(minWidth: 26, minHeight: 26)
                .background(Color.accentText.opacity(0.1), in: Circle())
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var cleanup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("enrollmentCleanupTitle").font(.headline).accessibilityAddTraits(.isHeader)
            Text("enrollmentCleanupReason").foregroundStyle(.secondaryText)
            Text("enrollmentCleanupSteps")
            Divider()
            Button(role: .destructive, action: deleteEnrollment) {
                Label("enrollmentDelete", systemImage: "trash")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(controller.busy)
            .accessibilityIdentifier("controlEnrollmentDelete")
        }
        .font(.subheadline)
        .padding()
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

private extension DeviceImageCacheStatus {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    var canClearCache: Bool {
        switch self {
        case .cached, .failed: true
        case .unconfigured, .pending: false
        }
    }

    var titleKey: LocalizedStringKey {
        switch self {
        case .unconfigured: "ddiStatusUnconfigured"
        case .pending: "ddiStatusPending"
        case .cached(_, false): "ddiStatusCached"
        case .cached(_, true): "ddiStatusCachedFallback"
        case .failed(let failure):
            switch failure {
            case .invalidURL, .insecureURL: "ddiFailInsecure"
            case .invalidManifest, .missingBundle, .invalidPath: "ddiFailManifest"
            case .hashMismatch: "ddiFailHashMismatch"
            case .downloadFailed, .storageFailed: "ddiFailDownload"
            case .ddiNotMounted: "ddiFailNotMounted"
            case .tssRejected: "ddiFailTSSRejected"
            case .timeout: "ddiFailTimeout"
            case .mountFailed: "ddiFailMount"
            }
        }
    }

    var guidanceKey: LocalizedStringKey? {
        switch self {
        case .failed: "ddiFailGuidance"
        default: nil
        }
    }
}

private extension ControlEnrollmentIssue {
    var message: LocalizedStringKey {
        switch self {
        case .unsupported: "enrollmentUnsupported"
        case .backgroundUnavailable: "enrollmentBackgroundUnavailable"
        case .expired: "enrollmentExpired"
        case .cancelled: "enrollmentCancelled"
        case .rejected: "enrollmentRejected"
        case .storageFailed: "enrollmentStorageFailed"
        case .busy: "enrollmentBusy"
        }
    }
}
#endif
