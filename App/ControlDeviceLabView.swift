#if canImport(SwiftUI) && canImport(UIKit) && MOBILE_DESK_LOCAL_TUNNEL_TEST
import SwiftUI
import UIKit

@MainActor
struct ControlDeviceLabView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let harness: ControlDeviceHarness

    var body: some View {
        ControlTargetTestView(onLanding: harness.recordLanding)
            .overlay(alignment: .top) {
                VStack(spacing: 4) {
                    HStack {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                Button("VPN 시작", action: harness.startVPN)
                                Button("VPN 중지", action: harness.stopVPN)
                                Button("상태", action: harness.refreshVPN)
                                Button("기기 등록", action: harness.startEnrollment)
                                Button("등록 삭제", role: .destructive, action: harness.deleteEnrollment)
                                    .accessibilityIdentifier("controlLabDeleteEnrollment")
                                Button("1회 탭", action: harness.requestSelfTap)
                                    .buttonStyle(.borderedProminent)
                                    .tint(.accentFill)
                                    .accessibilityIdentifier("controlLabSelfTapButton")
                                Button("편심 탭", action: harness.requestOffCenterTap)
                                    .accessibilityIdentifier("controlLabOffCenterTapButton")
                            }
                            .disabled(harness.busy || phase != .active)
                        }
                        .frame(height: 36)
                        Button("중지", role: .destructive, action: harness.stop)
                            .disabled(!harness.busy)
                        Button("닫기") {
                            harness.stop()
                            dismiss()
                        }
                        .disabled(harness.busy)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Text(verbatim: harness.summary)
                        .font(.caption.monospacedDigit())
                        .accessibilityIdentifier("controlDeviceSummary")
                }
                .padding(.top, 36)
                .padding([.horizontal, .bottom], 6)
                .background(.regularMaterial)
            }
            .onChange(of: phase) { _, value in
                if value != .active && harness.testing { harness.stop() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                harness.stop()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                if harness.testing { harness.stop() }
            }
            .onDisappear {
                if harness.testing { harness.stop() }
            }
    }
}
#endif
