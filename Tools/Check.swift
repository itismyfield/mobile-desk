import Foundation

@main
struct Check {
    #if DEBUG
    private static func benchmarkEndpoints() {
        var cases = 0
        var early = 0
        var missed = 0
        var falseFinishes = 0
        var delays = [Int]()
        var failures = [String]()

        func replay(_ name: String, _ language: String, voiceMS: [ClosedRange<Int>],
                    partials: [Int: String], expectedDelayMS: ClosedRange<Int> = 1000...1400,
                    inCar: Bool = false) {
            cases += 1
            var endpoint = DictationEndpoint(language: language)
            var lastVoice: Int?
            var firstFinish: Int?
            let end = (voiceMS.last?.upperBound ?? 0) + 4000
            for ms in stride(from: 0, through: end, by: 20) {
                let time = Double(ms) / 1000
                let voiced = voiceMS.contains { $0.contains(ms) }
                if voiced { lastVoice = ms }
                let road = -46.0 + min(8, time * 4)
                let music = ms % 500 < 100 ? 3.0 : 0.0
                let background = inCar ? road + music : -62
                endpoint.observe(levelDB: voiced ? -17 : background, at: time)
                if let text = partials[ms] { endpoint.transcript(text, at: time) }
                if firstFinish == nil && endpoint.shouldFinish(at: time) { firstFinish = ms }
            }

            switch (lastVoice, firstFinish) {
            case (nil, nil): return
            case (nil, _): falseFinishes += 1
            case (_, nil): missed += 1
            case let (last?, finish?) where finish < last: early += 1
            case let (last?, finish?):
                let delay = finish - last
                delays.append(delay)
                if expectedDelayMS.contains(delay) { return }
            }
            failures.append(name)
        }

        replay("short reply", "es-MX", voiceMS: [200...500], partials: [500: "Sí"],
               expectedDelayMS: 1000...1200)
        replay("self-correction", "ko-KR", voiceMS: [0...380, 2500...2680],
               partials: [380: "내일 오전에…", 1600: "내일 오전에 아니", 2600: "내일 오전에 아니 오후에"])
        replay("filler", "en-US", voiceMS: [200...800, 3000...3800],
               partials: [800: "Turn um", 3300: "Turn left", 3800: "Turn left here"])
        replay("clause break", "ko-KR", voiceMS: [0...860, 2300...2960],
               partials: [860: "역에 도착하면,", 2960: "역에 도착하면, 전화해 주세요."])
        replay("late revision", "fr-FR", voiceMS: [200...800],
               partials: [800: "À mardi", 1700: "À midi", 2100: " À midi "], expectedDelayMS: 1400...1500)
        replay("long request in car", "en-US", voiceMS: [1000...7000],
               partials: [2000: "Find a place", 7000: "Find a place to stop along the way home"],
               expectedDelayMS: 1750...1950, inCar: true)
        replay("road and music only", "en-US", voiceMS: [], partials: [500: "Go"], inCar: true)

        let mean = delays.reduce(0, +) / max(1, delays.count)
        print("Synthetic endpoints: \(cases) cases, \(early) early, \(missed) missed, " +
              "\(falseFinishes) without speech, delay mean/max \(mean)/\(delays.max() ?? 0) ms")
        precondition(failures.isEmpty, "Endpoint failures: \(failures)")
    }
    #endif

    static func main() async throws {
        try CallProfileCheck.run()
        try await MementoCheck.run()
        let languages = SpeechLocale(supported: ["ar-SA", "en-GB", "en-US", "ko-KR", "fr-CA"])
        precondition(languages.resolve("", preferred: ["en"], current: "en_US") == "en-US")
        precondition(languages.resolve("ko_KR", preferred: ["en"], current: "en_US") == "ko-KR")
        precondition(languages.resolve("fr-CA", preferred: ["ko"], current: "ko_KR") == "fr-CA")
        let partial = DictationEvent(text: "내일 일정", isFinal: false, failed: false)
        precondition(partial == .partial("내일 일정"))
        let failed = DictationEvent(text: "incomplete", isFinal: false, failed: true)
        precondition(failed == .failure && failed?.draftText == nil)
        let blank = DictationEvent(text: " \n", isFinal: true, failed: false)
        precondition(blank == .final(" \n") && blank?.draftText == nil)
        precondition(DictationEvent(text: nil, isFinal: false, failed: false) == nil)
        precondition(DictationEvent(text: nil, isFinal: true, failed: false) == .final(nil))
        precondition(DictationEvent(text: "Ready", isFinal: true, failed: true) == .final("Ready"))
        #if DEBUG
        benchmarkEndpoints()
        #endif
        print("OK")
    }
}
