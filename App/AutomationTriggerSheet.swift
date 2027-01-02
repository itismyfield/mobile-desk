import Foundation
import SwiftUI

enum AutomationDateFormat {
    static let kstTimeZone = TimeZone(identifier: "Asia/Seoul") ?? TimeZone(secondsFromGMT: 9 * 3600)!

    static var kstCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = kstTimeZone
        return calendar
    }

    static func parseRFC3339(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: trimmed) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    static func rfc3339KST(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = kstTimeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func displayKST(_ date: Date, now: Date = Date(), locale: Locale) -> String {
        let calendar = kstCalendar
        let isKorean = locale.language.languageCode?.identifier == "ko"
        let timeFormatter = DateFormatter()
        timeFormatter.calendar = calendar
        timeFormatter.timeZone = kstTimeZone
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm"
        let hm = timeFormatter.string(from: date)

        if calendar.isDate(date, inSameDayAs: now) {
            return isKorean ? "오늘 \(hm)" : "Today \(hm)"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return isKorean ? "내일 \(hm)" : "Tomorrow \(hm)"
        }
        let nowYear = calendar.component(.year, from: now)
        let targetYear = calendar.component(.year, from: date)
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = calendar
        dateFormatter.timeZone = kstTimeZone
        if isKorean {
            dateFormatter.locale = Locale(identifier: "ko_KR")
            dateFormatter.dateFormat = nowYear == targetYear ? "M월 d일 HH:mm" : "yyyy.MM.dd HH:mm"
        } else {
            dateFormatter.locale = Locale(identifier: "en_US")
            dateFormatter.dateFormat = nowYear == targetYear ? "MMM d, HH:mm" : "yyyy-MM-dd HH:mm"
        }
        return dateFormatter.string(from: date)
    }

    static func displayKST(_ raw: String?, now: Date = Date(), locale: Locale) -> String? {
        guard let date = parseRFC3339(raw) else { return nil }
        return displayKST(date, now: now, locale: locale)
    }

    static func validScheduleExpr(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 128,
              !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r") else {
            return false
        }
        if trimmed.hasPrefix("@every ") {
            let dur = trimmed.dropFirst("@every ".count).trimmingCharacters(in: .whitespaces)
            guard dur.count >= 2,
                  let unit = dur.last,
                  unit == "s" || unit == "m" || unit == "h" || unit == "d" else {
                return false
            }
            guard let count = UInt64(dur.dropLast()), count >= 1 else {
                return false
            }
            return true
        }
        let fields = trimmed.split(whereSeparator: \.isWhitespace)
        return fields.count == 5
    }

    static func nextDate(
        for repeatMode: AutomationRepeatMode,
        hour: Int,
        minute: Int,
        weekdays: Set<Int>,
        dayOfMonth: Int,
        customExpr: String,
        now: Date = Date()
    ) -> Date? {
        let calendar = kstCalendar
        switch repeatMode {
        case .daily:
            return nextMatchingDate(hour: hour, minute: minute, allowedCronWeekdays: nil, now: now, calendar: calendar)
        case .weekdays:
            return nextMatchingDate(hour: hour, minute: minute, allowedCronWeekdays: [1, 2, 3, 4, 5], now: now, calendar: calendar)
        case .weekly:
            guard !weekdays.isEmpty else { return nil }
            return nextMatchingDate(hour: hour, minute: minute, allowedCronWeekdays: weekdays, now: now, calendar: calendar)
        case .monthly:
            for offset in 0...13 {
                guard let baseMonth = calendar.date(byAdding: .month, value: offset, to: now) else { continue }
                var comps = calendar.dateComponents([.year, .month], from: baseMonth)
                comps.day = dayOfMonth
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                guard let candidate = calendar.date(from: comps),
                      calendar.component(.month, from: candidate) == comps.month,
                      calendar.component(.day, from: candidate) == dayOfMonth,
                      candidate > now else {
                    continue
                }
                return candidate
            }
            return nil
        case .custom:
            let trimmed = customExpr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard validScheduleExpr(trimmed) else { return nil }
            if trimmed.hasPrefix("@every ") {
                let dur = trimmed.dropFirst("@every ".count).trimmingCharacters(in: .whitespaces)
                guard let unit = dur.last, let value = Double(dur.dropLast()), value >= 1 else { return nil }
                let multiplier: Double
                switch unit {
                case "s": multiplier = 1
                case "m": multiplier = 60
                case "h": multiplier = 3600
                case "d": multiplier = 86400
                default: return nil
                }
                return now.addingTimeInterval(value * multiplier)
            }
            return nil
        }
    }

    private static func nextMatchingDate(
        hour: Int,
        minute: Int,
        allowedCronWeekdays: Set<Int>?,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        for dayOffset in 0...8 {
            guard let baseDay = calendar.date(byAdding: .day, value: dayOffset, to: now) else { continue }
            var comps = calendar.dateComponents([.year, .month, .day], from: baseDay)
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            guard let candidate = calendar.date(from: comps), candidate > now else { continue }
            if let allowedCronWeekdays {
                let gregorianWeekday = calendar.component(.weekday, from: candidate)
                let cronWeekday = gregorianWeekday - 1
                if !allowedCronWeekdays.contains(cronWeekday) {
                    continue
                }
            }
            return candidate
        }
        return nil
    }
}

enum AutomationTimeMode: String, CaseIterable, Identifiable, Sendable {
    case recurring
    case oneShot

    var id: String { rawValue }
}

enum AutomationRepeatMode: String, CaseIterable, Identifiable, Sendable {
    case daily
    case weekdays
    case weekly
    case monthly
    case custom

    var id: String { rawValue }
}

enum AutomationWebCondition: String, CaseIterable, Identifiable, Sendable {
    case changed
    case contains
    case status

    var id: String { rawValue }
}

enum AutomationCheckInterval: String, CaseIterable, Identifiable, Sendable {
    case oneMinute = "@every 1m"
    case fiveMinutes = "@every 5m"
    case fifteenMinutes = "@every 15m"
    case oneHour = "@every 1h"
    case oneDay = "@every 1d"

    var id: String { rawValue }

    var labelKey: LocalizedStringKey {
        switch self {
        case .oneMinute: "autoPresetCheck1m"
        case .fiveMinutes: "autoPresetCheck5m"
        case .fifteenMinutes: "autoPresetCheck15m"
        case .oneHour: "autoPresetCheck1h"
        case .oneDay: "autoPresetCheck1d"
        }
    }
}

struct AutomationQuickPreset: Identifiable, Sendable, Equatable {
    let id: String
    let triggerKind: BridgeAutomationTriggerKind
    let timeMode: AutomationTimeMode
    let repeatMode: AutomationRepeatMode
    let hour: Int
    let minute: Int
    let oneShotOffsetSeconds: TimeInterval?
    let checkInterval: AutomationCheckInterval
    let webCondition: AutomationWebCondition
    let title: String?
    let prompt: String?

    init(
        id: String,
        triggerKind: BridgeAutomationTriggerKind,
        timeMode: AutomationTimeMode = .recurring,
        repeatMode: AutomationRepeatMode = .daily,
        hour: Int = 9,
        minute: Int = 0,
        oneShotOffsetSeconds: TimeInterval? = nil,
        checkInterval: AutomationCheckInterval = .fiveMinutes,
        webCondition: AutomationWebCondition = .changed,
        title: String? = nil,
        prompt: String? = nil
    ) {
        self.id = id
        self.triggerKind = triggerKind
        self.timeMode = timeMode
        self.repeatMode = repeatMode
        self.hour = hour
        self.minute = minute
        self.oneShotOffsetSeconds = oneShotOffsetSeconds
        self.checkInterval = checkInterval
        self.webCondition = webCondition
        self.title = title
        self.prompt = prompt
    }
}

extension BridgeAutomationTriggerKind {
    static let builtinTriggers: [BridgeAutomationTriggerKind] = [.time, .mail, .web, .build]

    func iconName(oneShot: Bool = false) -> String {
        switch self {
        case .time: oneShot ? "clock" : "calendar.badge.clock"
        case .mail: "envelope"
        case .web: "globe"
        case .build: "hammer"
        case .file: "doc.text.magnifyingglass"
        }
    }

    var titleKey: LocalizedStringKey {
        switch self {
        case .time: "autoTriggerTimeTitle"
        case .mail: "autoTriggerMailTitle"
        case .web: "autoTriggerWebTitle"
        case .build: "autoTriggerBuildTitle"
        case .file: "autoTriggerFileTitle"
        }
    }

    var subtitleKey: LocalizedStringKey {
        switch self {
        case .time: "autoTriggerTimeSubtitle"
        case .mail: "autoTriggerMailSubtitle"
        case .web: "autoTriggerWebSubtitle"
        case .build: "autoTriggerBuildSubtitle"
        case .file: "autoTriggerFileSubtitle"
        }
    }

    func localizedTitle(_ locale: Locale) -> String {
        let isKorean = locale.language.languageCode?.identifier == "ko"
        switch self {
        case .time: return isKorean ? "정해진 시각" : "Schedule"
        case .mail: return isKorean ? "메일 도착" : "Mail arrival"
        case .web: return isKorean ? "웹 페이지 변경" : "Web change"
        case .build: return isKorean ? "빌드 완료" : "Build finished"
        case .file: return isKorean ? "파일 감시" : "File watch"
        }
    }
}

@MainActor
@Observable
final class AutomationDraftModel: Identifiable {
    let id = UUID()
    var triggerKind: BridgeAutomationTriggerKind
    var agentID: String
    var name: String
    var prompt: String

    var timeMode: AutomationTimeMode
    var repeatMode: AutomationRepeatMode
    var timeOfDay: Date
    var selectedWeekdays: Set<Int>
    var dayOfMonth: Int
    var customSchedule: String
    var oneShotDate: Date

    var mailFromContains: String
    var mailSubjectContains: String

    var webURL: String
    var webCondition: AutomationWebCondition
    var webContains: String
    var webStatusText: String

    var buildRepo: String
    var buildRunIDText: String

    var filePath: String
    var fileContains: String

    var checkInterval: AutomationCheckInterval
    var watchOneShot: Bool
    var hasExpiration: Bool
    var expiresAt: Date

    init(
        triggerKind: BridgeAutomationTriggerKind,
        agentID: String,
        preset: AutomationQuickPreset? = nil,
        now: Date = Date()
    ) {
        self.triggerKind = preset?.triggerKind ?? triggerKind
        self.agentID = agentID
        self.name = preset?.title ?? ""
        self.prompt = preset?.prompt ?? ""

        self.timeMode = preset?.timeMode ?? .recurring
        self.repeatMode = preset?.repeatMode ?? .daily
        self.selectedWeekdays = [1, 2, 3, 4, 5]
        self.dayOfMonth = AutomationDateFormat.kstCalendar.component(.day, from: now)
        self.customSchedule = "@every 15m"

        let calendar = AutomationDateFormat.kstCalendar
        var timeComps = calendar.dateComponents([.year, .month, .day], from: now)
        timeComps.hour = preset?.hour ?? 9
        timeComps.minute = preset?.minute ?? 0
        timeComps.second = 0
        self.timeOfDay = calendar.date(from: timeComps) ?? now

        let oneShotOffset = preset?.oneShotOffsetSeconds ?? 3600
        self.oneShotDate = now.addingTimeInterval(oneShotOffset)

        self.mailFromContains = ""
        self.mailSubjectContains = ""

        self.webURL = ""
        self.webCondition = preset?.webCondition ?? .changed
        self.webContains = ""
        self.webStatusText = "200"

        self.buildRepo = ""
        self.buildRunIDText = ""

        self.filePath = ""
        self.fileContains = ""

        self.checkInterval = preset?.checkInterval ?? (triggerKind == .file ? .oneMinute : .fiveMinutes)
        self.watchOneShot = true
        self.hasExpiration = false
        self.expiresAt = now.addingTimeInterval(24 * 3600)
    }

    var hasUserInput: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !mailFromContains.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !mailSubjectContains.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !webURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !buildRepo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !buildRunIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !filePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var promptByteCount: Int {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }

    var fileWatchInputByteCount: Int {
        let cleanPath = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanContains = fileContains.trimmingCharacters(in: .whitespacesAndNewlines)
        return BridgeAutomationDraft.estimatedFileWatchInputBytes(
            path: cleanPath,
            prompt: cleanPrompt,
            contains: cleanContains.isEmpty ? nil : cleanContains
        )
    }

    func toggleWeekday(_ cronDay: Int) {
        if selectedWeekdays.contains(cronDay) {
            selectedWeekdays.remove(cronDay)
        } else {
            selectedWeekdays.insert(cronDay)
        }
        AppHaptics.shared.gestureModeChanged()
    }

    func computedScheduleExpression() -> String? {
        let calendar = AutomationDateFormat.kstCalendar
        let hour = calendar.component(.hour, from: timeOfDay)
        let minute = calendar.component(.minute, from: timeOfDay)
        switch repeatMode {
        case .daily:
            return "\(minute) \(hour) * * *"
        case .weekdays:
            return "\(minute) \(hour) * * 1-5"
        case .weekly:
            let sorted = selectedWeekdays.sorted().map(String.init)
            guard !sorted.isEmpty else { return nil }
            return "\(minute) \(hour) * * \(sorted.joined(separator: ","))"
        case .monthly:
            return "\(minute) \(hour) \(dayOfMonth) * *"
        case .custom:
            let trimmed = customSchedule.trimmingCharacters(in: .whitespacesAndNewlines)
            return AutomationDateFormat.validScheduleExpr(trimmed) ? trimmed : nil
        }
    }

    func nextScheduledPreview(now: Date = Date(), locale: Locale) -> String? {
        guard triggerKind == .time else { return nil }
        switch timeMode {
        case .recurring:
            let calendar = AutomationDateFormat.kstCalendar
            let hour = calendar.component(.hour, from: timeOfDay)
            let minute = calendar.component(.minute, from: timeOfDay)
            guard let next = AutomationDateFormat.nextDate(
                for: repeatMode,
                hour: hour,
                minute: minute,
                weekdays: selectedWeekdays,
                dayOfMonth: dayOfMonth,
                customExpr: customSchedule,
                now: now
            ) else {
                return nil
            }
            return AutomationDateFormat.displayKST(next, now: now, locale: locale)
        case .oneShot:
            guard oneShotDate > now else { return nil }
            return AutomationDateFormat.displayKST(oneShotDate, now: now, locale: locale)
        }
    }

    func validationMessageResource(now: Date = Date()) -> LocalizedStringResource? {
        let cleanAgent = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanAgent.isEmpty {
            return LocalizedStringResource("autoEditorNoAgents")
        }
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanPrompt.isEmpty {
            return LocalizedStringResource("autoEditorPromptRequired")
        }
        if cleanPrompt.utf8.count > 8192 || cleanPrompt.contains("\0") {
            return LocalizedStringResource("autoEditorPromptTooLong")
        }
        if triggerKind != .time && hasExpiration && expiresAt <= now {
            return LocalizedStringResource("autoExpiresPastError")
        }
        switch triggerKind {
        case .time:
            switch timeMode {
            case .recurring:
                if repeatMode == .weekly && selectedWeekdays.isEmpty {
                    return LocalizedStringResource("autoWeekdaysRequired")
                }
                if computedScheduleExpression() == nil {
                    return LocalizedStringResource("autoCustomScheduleInvalid")
                }
            case .oneShot:
                if oneShotDate <= now {
                    return LocalizedStringResource("autoPastDateError")
                }
            }
        case .mail:
            let from = mailFromContains.trimmingCharacters(in: .whitespacesAndNewlines)
            let subject = mailSubjectContains.trimmingCharacters(in: .whitespacesAndNewlines)
            if from.isEmpty || subject.isEmpty {
                return LocalizedStringResource("autoMailConditionRequired")
            }
        case .web:
            let rawURL = webURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let comps = URLComponents(string: rawURL),
                  let scheme = comps.scheme?.lowercased(),
                  scheme == "https",
                  let host = comps.host, !host.isEmpty,
                  comps.user == nil, comps.password == nil,
                  !rawURL.contains(where: \.isWhitespace) else {
                return LocalizedStringResource("autoWebURLInvalid")
            }
            switch webCondition {
            case .changed:
                break
            case .contains:
                if webContains.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return LocalizedStringResource("autoWebContainsRequired")
                }
            case .status:
                guard let code = Int(webStatusText.trimmingCharacters(in: .whitespacesAndNewlines)),
                      (100...599).contains(code) else {
                    return LocalizedStringResource("autoWebStatusInvalid")
                }
            }
        case .build:
            let cleanRepo = buildRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = cleanRepo.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count != 2 || parts[0].isEmpty || parts[1].isEmpty || cleanRepo.contains(where: \.isWhitespace) {
                return LocalizedStringResource("autoBuildRepoInvalid")
            }
            guard let runID = Int(buildRunIDText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  runID >= 1 else {
                return LocalizedStringResource("autoBuildRunIDInvalid")
            }
        case .file:
            let cleanPath = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanPath.isEmpty || cleanPath.contains("\0") || cleanPath.contains("\n") || cleanPath.contains("\r") {
                return LocalizedStringResource("autoFilePathRequired")
            }
            if fileWatchInputByteCount > 2048 {
                return LocalizedStringResource("autoFileInputTooLong")
            }
        }
        return nil
    }

    func buildDraft(now: Date = Date(), originID: String? = nil) throws -> BridgeAutomationDraft {
        if validationMessageResource(now: now) != nil {
            throw BridgeError.invalidInput
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String? = cleanName.isEmpty ? nil : cleanName
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExpires: String? = (triggerKind != .time && hasExpiration)
            ? AutomationDateFormat.rfc3339KST(from: expiresAt)
            : nil

        switch triggerKind {
        case .time:
            switch timeMode {
            case .recurring:
                guard let expr = computedScheduleExpression() else {
                    throw BridgeError.invalidInput
                }
                return BridgeAutomationDraft(
                    agentID: cleanAgent,
                    triggerKind: .time,
                    originID: originID,
                    name: resolvedName,
                    prompt: cleanPrompt,
                    schedule: expr,
                    oneShot: false
                )
            case .oneShot:
                return BridgeAutomationDraft(
                    agentID: cleanAgent,
                    triggerKind: .time,
                    originID: originID,
                    name: resolvedName,
                    prompt: cleanPrompt,
                    nextDueAt: AutomationDateFormat.rfc3339KST(from: oneShotDate),
                    oneShot: true
                )
            }
        case .mail:
            return BridgeAutomationDraft(
                agentID: cleanAgent,
                triggerKind: .mail,
                originID: originID,
                name: resolvedName,
                prompt: cleanPrompt,
                fromContains: mailFromContains,
                subjectContains: mailSubjectContains,
                checkInterval: checkInterval.rawValue,
                expiresAt: cleanExpires
            )
        case .web:
            let containsValue: String? = webCondition == .contains ? webContains : nil
            let statusValue: Int? = webCondition == .status
                ? Int(webStatusText.trimmingCharacters(in: .whitespacesAndNewlines))
                : nil
            return BridgeAutomationDraft(
                agentID: cleanAgent,
                triggerKind: .web,
                originID: originID,
                name: resolvedName,
                prompt: cleanPrompt,
                oneShot: webCondition == .changed ? true : watchOneShot,
                url: webURL,
                webContains: containsValue,
                webStatus: statusValue,
                checkInterval: checkInterval.rawValue,
                expiresAt: cleanExpires
            )
        case .build:
            let runID = Int(buildRunIDText.trimmingCharacters(in: .whitespacesAndNewlines))
            return BridgeAutomationDraft(
                agentID: cleanAgent,
                triggerKind: .build,
                originID: originID,
                name: resolvedName,
                prompt: cleanPrompt,
                repo: buildRepo,
                runID: runID,
                checkInterval: checkInterval.rawValue,
                expiresAt: cleanExpires
            )
        case .file:
            return BridgeAutomationDraft(
                agentID: cleanAgent,
                triggerKind: .file,
                originID: originID,
                name: resolvedName,
                prompt: cleanPrompt,
                oneShot: watchOneShot,
                path: filePath,
                fileContains: fileContains,
                checkInterval: checkInterval.rawValue,
                expiresAt: cleanExpires
            )
        }
    }
}

struct AutomationTriggerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isSelecting = false

    let availableTriggers: [BridgeAutomationTriggerKind]
    let onSelect: (BridgeAutomationTriggerKind, AutomationQuickPreset?) -> Void

    init(
        availableTriggers: [BridgeAutomationTriggerKind] = BridgeAutomationTriggerKind.builtinTriggers,
        onSelect: @escaping (BridgeAutomationTriggerKind, AutomationQuickPreset?) -> Void
    ) {
        self.availableTriggers = availableTriggers
        self.onSelect = onSelect
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(availableTriggers) { kind in
                        triggerRow(kind)
                    }
                } header: {
                    Text("autoTriggerSheetSubtitle")
                        .textCase(nil)
                        .foregroundStyle(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("autoTriggerSheetTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") {
                        dismiss()
                    }
                    .tint(.primary)
                    .accessibilityIdentifier("triggerSheetClose")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .presentationDragIndicator(.visible)
    }

    private func triggerRow(_ kind: BridgeAutomationTriggerKind) -> some View {
        Button {
            select(kind, preset: nil)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: kind.iconName())
                    .font(.body)
                    .foregroundStyle(.secondaryText)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(width: 26, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.titleKey)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Text(kind.subtitleKey)
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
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
        .disabled(isSelecting)
        .accessibilityIdentifier("triggerRow-\(kind.rawValue)")
        .contextMenu {
            quickMenuItems(for: kind)
        }
    }

    @ViewBuilder
    private func quickMenuItems(for kind: BridgeAutomationTriggerKind) -> some View {
        switch kind {
        case .time:
            Button("autoPresetDailyMorning") {
                select(.time, preset: AutomationQuickPreset(id: "daily-morning", triggerKind: .time, timeMode: .recurring, repeatMode: .daily, hour: 9, minute: 0))
            }
            Button("autoPresetWeekdayMorning") {
                select(.time, preset: AutomationQuickPreset(id: "weekday-morning", triggerKind: .time, timeMode: .recurring, repeatMode: .weekdays, hour: 9, minute: 0))
            }
            Button("autoPresetDailyEvening") {
                select(.time, preset: AutomationQuickPreset(id: "daily-evening", triggerKind: .time, timeMode: .recurring, repeatMode: .daily, hour: 21, minute: 0))
            }
            Button("autoPresetOneShotHour") {
                select(.time, preset: AutomationQuickPreset(id: "oneshot-1h", triggerKind: .time, timeMode: .oneShot, oneShotOffsetSeconds: 3600))
            }
        case .mail:
            Button("autoPresetCheck5m") {
                select(.mail, preset: AutomationQuickPreset(id: "mail-5m", triggerKind: .mail, checkInterval: .fiveMinutes))
            }
            Button("autoPresetCheck15m") {
                select(.mail, preset: AutomationQuickPreset(id: "mail-15m", triggerKind: .mail, checkInterval: .fifteenMinutes))
            }
        case .web:
            Button("autoPresetCheck5m") {
                select(.web, preset: AutomationQuickPreset(id: "web-5m", triggerKind: .web, checkInterval: .fiveMinutes, webCondition: .changed))
            }
            Button("autoPresetCheck15m") {
                select(.web, preset: AutomationQuickPreset(id: "web-15m", triggerKind: .web, checkInterval: .fifteenMinutes, webCondition: .contains))
            }
        case .build:
            Button("autoPresetCheck5m") {
                select(.build, preset: AutomationQuickPreset(id: "build-5m", triggerKind: .build, checkInterval: .fiveMinutes))
            }
            Button("autoPresetCheck1m") {
                select(.build, preset: AutomationQuickPreset(id: "build-1m", triggerKind: .build, checkInterval: .oneMinute))
            }
        case .file:
            Button("autoPresetCheck1m") {
                select(.file, preset: AutomationQuickPreset(id: "file-1m", triggerKind: .file, checkInterval: .oneMinute))
            }
            Button("autoPresetCheck5m") {
                select(.file, preset: AutomationQuickPreset(id: "file-5m", triggerKind: .file, checkInterval: .fiveMinutes))
            }
        }
    }

    private func select(_ kind: BridgeAutomationTriggerKind, preset: AutomationQuickPreset?) {
        guard !isSelecting else { return }
        isSelecting = true
        AppHaptics.shared.gestureModeChanged()
        onSelect(kind, preset)
        dismiss()
    }
}

private enum EditorErrorMessage: Equatable {
    case resource(LocalizedStringResource)
    case verbatim(String)
}

struct AutomationEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var draft: AutomationDraftModel
    let agents: [BridgeAgent]
    let availableTriggers: [BridgeAutomationTriggerKind]
    let onSave: (BridgeAutomationDraft) async throws -> BridgeAutomation

    @State private var isSaving = false
    @State private var errorMessage: EditorErrorMessage?
    @State private var confirmingDiscard = false
    @State private var showsTimeWheel = false
    @State private var submissionFingerprint: Data?
    @State private var submissionOriginID: String?
    @FocusState private var nameFocused: Bool
    @FocusState private var promptFocused: Bool

    init(
        draft: AutomationDraftModel,
        agents: [BridgeAgent],
        availableTriggers: [BridgeAutomationTriggerKind] = BridgeAutomationTriggerKind.builtinTriggers,
        onSave: @escaping (BridgeAutomationDraft) async throws -> BridgeAutomation
    ) {
        self.draft = draft
        self.agents = agents
        self.availableTriggers = availableTriggers
        self.onSave = onSave
    }

    private static let weekdayItems: [(cron: Int, key: LocalizedStringKey)] = [
        (1, "autoWeekdayMon"),
        (2, "autoWeekdayTue"),
        (3, "autoWeekdayWed"),
        (4, "autoWeekdayThu"),
        (5, "autoWeekdayFri"),
        (6, "autoWeekdaySat"),
        (0, "autoWeekdaySun")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("autoEditorTrigger") {
                        Menu {
                            Picker("autoEditorTrigger", selection: $draft.triggerKind) {
                                ForEach(availableTriggers) { kind in
                                    Label(kind.titleKey, systemImage: kind.iconName())
                                        .tag(kind)
                                }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: draft.triggerKind.iconName())
                                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                                    .accessibilityHidden(true)
                                Text(draft.triggerKind.titleKey)
                                    .multilineTextAlignment(.trailing)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(.secondaryText)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .tint(.secondaryText)
                        .accessibilityLabel("autoEditorTrigger")
                        .accessibilityValue(Text(draft.triggerKind.titleKey))
                        .accessibilityIdentifier("editorTriggerPicker")
                    }
                    .onChange(of: draft.triggerKind) { _, newValue in
                        AppHaptics.shared.gestureModeChanged()
                        errorMessage = nil
                        if newValue == .file && draft.checkInterval == .fiveMinutes {
                            draft.checkInterval = .oneMinute
                        }
                    }

                    if agents.isEmpty {
                        Text("autoEditorNoAgents")
                            .font(.footnote)
                            .foregroundStyle(.secondaryText)
                    } else {
                        Picker("autoEditorAgent", selection: $draft.agentID) {
                            ForEach(agents) { agent in
                                Text(verbatim: agent.title(locale))
                                    .tag(agent.id)
                            }
                        }
                        .tint(.secondaryText)
                        .accessibilityIdentifier("editorAgentPicker")
                    }
                }

                Section {
                    WrappingTextField(label: "autoEditorName", placeholder: "autoEditorNamePlaceholder", text: $draft.name, focused: $nameFocused)
                        .background {
                            Color.clear
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                                .onTapGesture { nameFocused = true }
                        }
                        .accessibilityIdentifier("editorNameField")

                    TextField(
                        "autoEditorPromptPlaceholder", text: $draft.prompt,
                        prompt: Text("autoEditorPromptPlaceholder").foregroundStyle(.secondaryText), axis: .vertical
                    )
                        .lineLimit(4...10)
                        .focused($promptFocused)
                        .accessibilityLabel("autoEditorPrompt")
                        .accessibilityIdentifier("editorPromptField")
                } header: {
                    Text("autoEditorPrompt").foregroundStyle(.secondaryText)
                } footer: {
                    if draft.promptByteCount > 7000 {
                        Text(verbatim: "\(draft.promptByteCount) / 8192 B")
                            .monospacedDigit()
                            .foregroundStyle(draft.promptByteCount > 8192 ? .dangerText : .secondaryText)
                    }
                }

                triggerConfigSection
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let errorMessage {
                    editorErrorBanner(errorMessage)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("autoEditorTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel", role: .cancel) {
                        if draft.hasUserInput {
                            confirmingDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(isSaving)
                    .tint(.primary)
                    .accessibilityIdentifier("editorCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                            .accessibilityIdentifier("editorSaving")
                    } else {
                        Button("autoEditorSave") {
                            submit()
                        }
                        .fontWeight(.semibold)
                        .disabled(agents.isEmpty)
                        .tint(.primary)
                        .accessibilityIdentifier("editorSave")
                    }
                }
            }
            .alert("autoDiscardTitle", isPresented: $confirmingDiscard) {
                Button("autoDiscardConfirm", role: .destructive) {
                    dismiss()
                }
                Button("autoKeepEditing", role: .cancel) {}
            } message: {
                Text("autoDiscardMessage")
            }
        }
        .interactiveDismissDisabled(draft.hasUserInput || isSaving)
    }

    private func resolvedErrorText(_ message: EditorErrorMessage) -> String {
        switch message {
        case .resource(var resource):
            resource.locale = locale
            return String(localized: resource)
        case .verbatim(let text):
            return text
        }
    }

    private func editorErrorBanner(_ message: EditorErrorMessage) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.dangerText)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(verbatim: resolvedErrorText(message))
                .font(.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("editorErrorText")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.10), ignoresSafeAreaEdges: [])
        .background(Color(uiColor: .systemGroupedBackground))
        .overlay(alignment: .bottom) {
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editorErrorBanner")
    }

    @ViewBuilder
    private var triggerConfigSection: some View {
        switch draft.triggerKind {
        case .time:
            timeConfigSection
        case .mail:
            mailConfigSection
        case .web:
            webConfigSection
        case .build:
            buildConfigSection
        case .file:
            fileConfigSection
        }
    }

    private var weekdayButtons: some View {
        ForEach(Self.weekdayItems, id: \.cron) { item in
            let selected = draft.selectedWeekdays.contains(item.cron)
            Button {
                draft.toggleWeekday(item.cron)
            } label: {
                Text(item.key)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .padding(dynamicTypeSize.isAccessibilitySize ? 10 : 0)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 72 : 44)
                    .background(
                        selected ? Color.accentFill : Color(uiColor: .tertiarySystemFill),
                        in: Circle()
                    )
                    .foregroundStyle(selected ? .white : .primary)
                    .padding(.horizontal, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("editorWeekday-\(item.cron)")
        }
    }

    @ViewBuilder
    private var timeOfDayRow: some View {
        let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: AutomationDateFormat.kstTimeZone)
        Button {
            showsTimeWheel.toggle()
        } label: {
            AdaptiveAccessibilityStack(horizontalSpacing: 12, verticalSpacing: 6) {
                Text("autoTimeOfDay").foregroundStyle(.primary)
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Text(draft.timeOfDay, format: style)
                    .foregroundStyle(showsTimeWheel ? .accentText : .primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -8)
        .accessibilityIdentifier("editorTimeOfDay")
        if showsTimeWheel {
            DatePicker("autoTimeOfDay", selection: $draft.timeOfDay, displayedComponents: .hourAndMinute)
                .datePickerStyle(.wheel)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .environment(\.timeZone, AutomationDateFormat.kstTimeZone)
        }
    }

    private var timeConfigSection: some View {
        let now = Date()
        let preview = draft.nextScheduledPreview(now: now, locale: locale)
        return Section {
            SegmentedChoice(title: Text("autoTimeMode"), selection: $draft.timeMode, options: [
                (.recurring, Text("autoTimeRecurring")),
                (.oneShot, Text("autoTimeOneShot"))
            ])
            .onChange(of: draft.timeMode) { _, _ in
                AppHaptics.shared.gestureModeChanged()
                errorMessage = nil
            }
            .accessibilityIdentifier("editorTimeMode")

            if draft.timeMode == .recurring {
                Picker("autoRepeatMode", selection: $draft.repeatMode) {
                    Text("autoRepeatDaily").tag(AutomationRepeatMode.daily)
                    Text("autoRepeatWeekdays").tag(AutomationRepeatMode.weekdays)
                    Text("autoRepeatWeekly").tag(AutomationRepeatMode.weekly)
                    Text("autoRepeatMonthly").tag(AutomationRepeatMode.monthly)
                    Text("autoRepeatCustom").tag(AutomationRepeatMode.custom)
                }
                .onChange(of: draft.repeatMode) { _, _ in
                    AppHaptics.shared.gestureModeChanged()
                    errorMessage = nil
                }
                .tint(.secondaryText)
                .accessibilityIdentifier("editorRepeatMode")

                if draft.repeatMode == .weekly {
                    Group {
                        if dynamicTypeSize.isAccessibilitySize {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 4)], spacing: 8) {
                                weekdayButtons
                            }
                        } else {
                            HStack(spacing: 0) { weekdayButtons }
                                .padding(.horizontal, -3)
                        }
                    }
                    .padding(.vertical, 4)
                }

                if draft.repeatMode == .monthly {
                    Picker("autoDayOfMonth", selection: $draft.dayOfMonth) {
                        ForEach(1...31, id: \.self) { day in
                            Text("autoDayOfMonthValue \(day)").tag(day)
                        }
                    }
                    .tint(.secondaryText)
                    .accessibilityIdentifier("editorDayOfMonth")
                }

                if draft.repeatMode == .custom {
                    TextField("autoCustomSchedulePlaceholder", text: $draft.customSchedule)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityLabel("autoCustomSchedule")
                        .accessibilityIdentifier("editorCustomSchedule")
                } else {
                    timeOfDayRow
                }
            } else {
                DatePicker(
                    "autoScheduledDate",
                    selection: $draft.oneShotDate,
                    in: now...,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .environment(\.timeZone, AutomationDateFormat.kstTimeZone)
                .accessibilityIdentifier("editorOneShotDate")

                if draft.oneShotDate <= now {
                    Text("autoPastDateError")
                        .font(.footnote)
                        .foregroundStyle(.dangerText)
                }
            }
        } header: {
            Text(draft.triggerKind.titleKey).foregroundStyle(.secondaryText)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let preview {
                    Text("autoNextPreview \(preview)")
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                if draft.timeMode == .recurring && draft.repeatMode == .monthly && draft.dayOfMonth >= 29 {
                    Text("autoShortMonthNote")
                }
            }
            .foregroundStyle(.secondaryText)
        }
    }

    private var mailConfigSection: some View {
        Section {
            TextField("autoMailFromPlaceholder", text: $draft.mailFromContains)
                .keyboardType(.emailAddress)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel("autoMailFrom")
                .accessibilityIdentifier("editorMailFrom")

            TextField("autoMailSubjectPlaceholder", text: $draft.mailSubjectContains)
                .accessibilityLabel("autoMailSubject")
                .accessibilityIdentifier("editorMailSubject")

            watchScheduleControls
        } header: {
            Text(draft.triggerKind.titleKey).foregroundStyle(.secondaryText)
        } footer: {
            Text("autoMailFooter").foregroundStyle(.secondaryText)
        }
    }

    private var webConfigSection: some View {
        Section {
            TextField("autoWebURLPlaceholder", text: $draft.webURL)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel("autoWebURL")
                .accessibilityIdentifier("editorWebURL")

            Picker("autoWebCondition", selection: $draft.webCondition) {
                Text("autoWebChanged").tag(AutomationWebCondition.changed)
                Text("autoWebContains").tag(AutomationWebCondition.contains)
                Text("autoWebStatus").tag(AutomationWebCondition.status)
            }
            .onChange(of: draft.webCondition) { _, newCondition in
                AppHaptics.shared.gestureModeChanged()
                if newCondition == .changed {
                    draft.watchOneShot = true
                }
            }
            .tint(.secondaryText)
            .accessibilityIdentifier("editorWebCondition")

            if draft.webCondition == .contains {
                TextField("autoWebContainsPlaceholder", text: $draft.webContains)
                    .accessibilityIdentifier("editorWebContains")
            } else if draft.webCondition == .status {
                TextField("autoWebStatusPlaceholder", text: $draft.webStatusText)
                    .keyboardType(.numberPad)
                    .monospacedDigit()
                    .accessibilityIdentifier("editorWebStatus")
            }

            if draft.webCondition != .changed {
                Toggle("autoWatchOneShotToggle", isOn: $draft.watchOneShot)
                    .accessibilityIdentifier("editorWatchOneShot")
            }

            watchScheduleControls
        } header: {
            Text(draft.triggerKind.titleKey).foregroundStyle(.secondaryText)
        } footer: {
            if draft.webCondition == .changed || draft.watchOneShot {
                Text("autoWatchOneShotNote").foregroundStyle(.secondaryText)
            } else {
                Text("autoWatchRepeatingNote").foregroundStyle(.secondaryText)
            }
        }
    }

    private var buildConfigSection: some View {
        Section {
            TextField("autoBuildRepoPlaceholder", text: $draft.buildRepo)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel("autoBuildRepo")
                .accessibilityIdentifier("editorBuildRepo")

            TextField("autoBuildRunIDPlaceholder", text: $draft.buildRunIDText)
                .keyboardType(.numberPad)
                .monospacedDigit()
                .accessibilityLabel("autoBuildRunID")
                .accessibilityIdentifier("editorBuildRunID")

            watchScheduleControls
        } header: {
            Text(draft.triggerKind.titleKey).foregroundStyle(.secondaryText)
        } footer: {
            Text("autoWatchOneShotNote").foregroundStyle(.secondaryText)
        }
    }

    private var fileConfigSection: some View {
        let byteCount = draft.fileWatchInputByteCount
        return Section {
            TextField("autoFilePathPlaceholder", text: $draft.filePath)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel("autoFilePath")
                .accessibilityIdentifier("editorFilePath")

            TextField("autoFileContainsPlaceholder", text: $draft.fileContains)
                .accessibilityLabel("autoFileContains")
                .accessibilityIdentifier("editorFileContains")

            Toggle("autoWatchOneShotToggle", isOn: $draft.watchOneShot)
                .accessibilityIdentifier("editorWatchOneShot")

            watchScheduleControls
        } header: {
            Text(draft.triggerKind.titleKey).foregroundStyle(.secondaryText)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(draft.watchOneShot ? "autoWatchOneShotNote" : "autoWatchRepeatingNote")
                Text("autoFileLimitNote")
                if byteCount > 1500 {
                    Text(verbatim: "\(byteCount) / 2048 B")
                        .monospacedDigit()
                        .foregroundStyle(byteCount > 2048 ? .dangerText : .secondaryText)
                }
            }
            .foregroundStyle(.secondaryText)
        }
    }

    @ViewBuilder
    private var watchScheduleControls: some View {
        Picker("autoCheckInterval", selection: $draft.checkInterval) {
            ForEach(AutomationCheckInterval.allCases) { option in
                Text(option.labelKey).tag(option)
            }
        }
        .tint(.secondaryText)
        .accessibilityIdentifier("editorCheckInterval")

        Toggle("autoExpiresToggle", isOn: $draft.hasExpiration)
            .accessibilityIdentifier("editorExpiresToggle")

        if draft.hasExpiration {
            DatePicker(
                "autoExpiresAt",
                selection: $draft.expiresAt,
                in: Date()...,
                displayedComponents: [.date, .hourAndMinute]
            )
            .environment(\.timeZone, AutomationDateFormat.kstTimeZone)
            .accessibilityIdentifier("editorExpiresAt")
        }
    }

    private func resolvedOriginID(for payload: BridgeAutomationDraft) -> String {
        let fingerprint: Data? = (try? payload.jsonObject(includeOriginID: false))
            .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        if let fingerprint, fingerprint == submissionFingerprint, let existing = submissionOriginID {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        submissionFingerprint = fingerprint
        submissionOriginID = fresh
        return fresh
    }

    private func submit() {
        guard !isSaving else { return }
        let now = Date()
        if let validation = draft.validationMessageResource(now: now) {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                errorMessage = .resource(validation)
            }
            AppHaptics.shared.swipeBlocked()
            if draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                promptFocused = true
            }
            return
        }

        let basePayload: BridgeAutomationDraft
        do {
            basePayload = try draft.buildDraft(now: now)
        } catch {
            withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                errorMessage = .resource(LocalizedStringResource("autoCreateFailed"))
            }
            AppHaptics.shared.replyFailed()
            return
        }

        var payload = basePayload
        payload.originID = resolvedOriginID(for: basePayload)

        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            do {
                _ = try await onSave(payload)
                isSaving = false
                AppHaptics.shared.replySent()
                dismiss()
            } catch let bridgeError as BridgeError {
                isSaving = false
                AppHaptics.shared.replyFailed()
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    switch bridgeError {
                    case .rateLimited:
                        errorMessage = .resource(LocalizedStringResource("autoRateLimited"))
                    case .unauthorized:
                        errorMessage = .resource(LocalizedStringResource("autoUnauthorized"))
                    case .serverRejected(_, let message):
                        if let message, !message.isEmpty {
                            errorMessage = .verbatim(message)
                        } else {
                            errorMessage = .resource(LocalizedStringResource("autoCreateFailed"))
                        }
                    default:
                        errorMessage = .resource(LocalizedStringResource("autoCreateFailed"))
                    }
                }
            } catch {
                isSaving = false
                AppHaptics.shared.replyFailed()
                withAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
                    errorMessage = .resource(LocalizedStringResource("autoCreateFailed"))
                }
            }
        }
    }
}
