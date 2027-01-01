import Foundation
import Observation

@MainActor
@Observable
final class CallTextDraft {
    var text = ""
    private var returned: [String] = []
    private var generation = 0

    var canSend: Bool { SkydiveChannelCodec.sanitizedTextInput(text) != nil }

    func send(with runtime: CallRuntime, haptics: AppHaptics = .shared) async {
        guard let message = SkydiveChannelCodec.sanitizedTextInput(text) else { return }
        text = ""
        returned = []
        let started = generation
        let sent = await runtime.sendText(message)
        guard started == generation else { return }
        if sent {
            runtime.clearUnsentTextNotice()
        } else {
            updateReturned { $0.append(message) }
            runtime.noticeUnsentText()
        }
        haptics.finished(sent)
    }

    func retry(with runtime: CallRuntime, haptics: AppHaptics = .shared) async {
        guard let message = runtime.failedBridgeUtterance else { return }
        var wasReturned = false
        updateReturned { messages in
            guard let index = messages.lastIndex(of: message) else { return }
            messages.remove(at: index)
            wasReturned = true
        }
        let started = generation
        let sent = await runtime.retryFailedPCAgentUtterance()
        guard started == generation else { return }
        if !sent, wasReturned { updateReturned { $0.append(message) } }
        haptics.finished(sent)
    }

    func discard() {
        generation += 1
        text = ""
        returned = []
    }

    private func updateReturned(_ change: (inout [String]) -> Void) {
        let shown = returned.joined(separator: " ")
        var typed = text
        if text.hasPrefix(shown) {
            typed = String(text.dropFirst(shown.count).drop(while: \.isWhitespace))
        } else {
            returned = []
        }
        change(&returned)
        text = (returned + [typed]).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
