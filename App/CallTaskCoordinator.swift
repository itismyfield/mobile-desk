import Foundation
#if os(iOS)
import UserNotifications
#endif

extension CallRuntime {
    var isUserSpeakingForTaskAnnouncement: Bool {
        if activeBridgeCall?.heardSpeechInCycle == true {
            return true
        }
        return micTracker.hasRecentSpeech(within: .seconds(1), at: .now)
    }

    var isAISpeakingForTaskAnnouncement: Bool {
        if activeBridgeCall?.isSpeaking == true {
            return true
        }
        if isTaskAnnouncementSpeaking {
            return true
        }
        #if os(iOS)
        if inkSpeaker.isSpeaking {
            return true
        }
        #endif
        return false
    }

    func syncTaskEventSubscription() {
        if hasSession {
            ensureTaskEventStreamRunning()
        } else {
            stopTaskEventStreamAndDeliverUnspoken()
        }
    }

    func ensureTaskEventStreamRunning() {
        guard taskEventStreamTask == nil else { return }
        if let customStream = taskEventStream {
            taskEventStreamTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let stream = await customStream(self.lastTaskEventSeq)
                for await event in stream {
                    guard !Task.isCancelled, self.hasSession else { break }
                    if let seq = event.seq {
                        self.lastTaskEventSeq = seq
                    }
                    self.handleIncomingTaskEvent(event)
                }
            }
            return
        }
        guard hasPCBridgeProbe else { return }
        let bridgeClient = taskEventBridgeClient
        taskEventStreamTask = Task { @MainActor [weak self] in
            var parser = BridgeTaskEventSSEParser()
            while let self, !Task.isCancelled, self.hasSession {
                do {
                    let (status, bytes) = try await bridgeClient.openTaskEventStream(
                        inCall: true,
                        lastEventID: self.lastTaskEventSeq
                    )
                    guard status == 200 else {
                        if status == 401 || status == 403 || status == 404 {
                            return
                        }
                        try await Task.sleep(for: .seconds(2))
                        continue
                    }
                    var lineDecoder = BridgeTaskEventLineDecoder()
                    for try await byte in bytes {
                        if Task.isCancelled || !self.hasSession { return }
                        if let line = lineDecoder.append(byte),
                           let event = parser.feedLine(line) {
                            if let seq = parser.lastEventID ?? event.seq {
                                self.lastTaskEventSeq = seq
                            }
                            self.handleIncomingTaskEvent(event)
                        }
                    }
                    if let trailing = lineDecoder.flush(),
                       let event = parser.feedLine(trailing) {
                        if let seq = parser.lastEventID ?? event.seq {
                            self.lastTaskEventSeq = seq
                        }
                        self.handleIncomingTaskEvent(event)
                    }
                    if let finalEvent = parser.finish() {
                        if let seq = parser.lastEventID ?? finalEvent.seq {
                            self.lastTaskEventSeq = seq
                        }
                        self.handleIncomingTaskEvent(finalEvent)
                    }
                } catch BridgeError.notPaired, BridgeError.unauthorized {
                    return
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled || !self.hasSession { return }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    func stopTaskEventStreamAndDeliverUnspoken() {
        taskEventStreamTask?.cancel()
        taskEventStreamTask = nil
        taskAnnouncementRetryTask?.cancel()
        taskAnnouncementRetryTask = nil
        isTaskAnnouncementSpeaking = false
        let unspoken = taskStatus.drainUnspokenOnCallEnd()
        taskStatus.clearSessionHistory()
        lastTaskEventSeq = nil
        for event in unspoken {
            if let onUnspokenTaskNotification {
                onUnspokenTaskNotification(event)
            } else if !hasPCBridgeProbe {
                postFallbackTaskNotification(event)
            }
        }
    }

    func handleIncomingTaskEvent(_ event: BridgeTaskFinishedEvent) {
        guard hasSession else { return }
        if taskStatus.enqueueFinishedTask(event) {
            flushTaskAnnouncementsIfReady()
        }
    }

    func flushTaskAnnouncementsIfReady() {
        guard hasSession else { return }
        guard case .live = state else { return }
        guard let next = taskStatus.beginNextAnnouncementIfReady(
            userSpeaking: isUserSpeakingForTaskAnnouncement,
            aiSpeaking: isAISpeakingForTaskAnnouncement
        ) else {
            scheduleTaskAnnouncementRetryIfNeeded()
            return
        }
        taskAnnouncementRetryTask?.cancel()
        taskAnnouncementRetryTask = nil
        let spoken = CallTaskStatusController.spokenAnnouncement(for: next, defaults: defaults)
        inkText = spoken
        spokenInkText = spoken
        isTaskAnnouncementSpeaking = true
        onBridgeSpeak?(spoken)
        #if os(iOS)
        inkSpeaker.speak(spoken)
        #else
        completeCurrentTaskAnnouncement()
        #endif
    }

    func completeCurrentTaskAnnouncement() {
        isTaskAnnouncementSpeaking = false
        guard let completed = taskStatus.completeInFlightAnnouncement() else {
            if !taskStatus.pendingAnnouncements.isEmpty {
                flushTaskAnnouncementsIfReady()
            }
            return
        }
        let dataPayload = CallTaskStatusController.aiDataPayload(for: completed)
        if let screenLoop = activeBridgeCall?.screenControl {
            Task { _ = await screenLoop.appendMemory(dataPayload) }
        } else if let activeID = connectionID, let skydiveTransport = transport as? SkydiveTransport {
            Task { @MainActor [weak self] in
                guard let self, self.connectionID == activeID, case .live = self.state else { return }
                _ = await skydiveTransport.sendText(dataPayload, connectionID: activeID)
            }
        }
        let eventID = completed.eventID
        if let onAckTaskEvent {
            Task { await onAckTaskEvent(eventID) }
        } else {
            let bridgeClient = taskEventBridgeClient
            Task { await bridgeClient.ackTaskEvent(id: eventID) }
        }
        if !taskStatus.pendingAnnouncements.isEmpty {
            flushTaskAnnouncementsIfReady()
        }
    }

    func taskAnnouncementPlaybackDidFinish(finished: Bool) {
        guard isTaskAnnouncementSpeaking else { return }
        if finished {
            completeCurrentTaskAnnouncement()
        } else {
            isTaskAnnouncementSpeaking = false
            taskStatus.cancelInFlightAnnouncement()
            scheduleTaskAnnouncementRetryIfNeeded()
        }
    }

    private func scheduleTaskAnnouncementRetryIfNeeded() {
        guard hasSession, !taskStatus.pendingAnnouncements.isEmpty, taskAnnouncementRetryTask == nil else {
            return
        }
        taskAnnouncementRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.taskAnnouncementRetryTask = nil
            self.flushTaskAnnouncementsIfReady()
        }
    }

    func failCurrentTask(reason: String, speak: Bool = true) {
        let spoken = taskStatus.markFailed(reason: reason, defaults: defaults)
        syncLiveActivityOnPublish()
        if speak {
            inkText = spoken
            spokenInkText = spoken
            onBridgeSpeak?(spoken)
            #if os(iOS)
            inkSpeaker.speak(spoken)
            #endif
        }
    }

    func markCurrentTaskUnknownIfInProgress(reason: String? = nil) {
        guard taskStatus.isTaskActive else { return }
        taskStatus.markUnknown(reason: reason)
        syncLiveActivityOnPublish()
    }

    private func postFallbackTaskNotification(_ event: BridgeTaskFinishedEvent) {
        #if os(iOS)
        let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (event.agentName.isEmpty ? "Mobile Desk" : event.agentName)
            : event.title
        let body = event.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? CallTaskStatusController.spokenAnnouncement(for: event, defaults: defaults)
            : event.summary
        let identifier = "mobileDesk.ext.\(event.eventID)"
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = [
            "kind": event.kind,
            "agent_id": event.agentID,
            "channel_id": event.channelID ?? ""
        ]
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        #else
        _ = event
        #endif
    }
}
