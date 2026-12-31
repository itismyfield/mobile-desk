import Foundation

@main
@MainActor
private enum ScreenShareCaptureCheck {
    private struct Failure: Error {
        let line: Int
    }

    private static var count = 0

    private static func check(_ ok: Bool, line: Int = #line) throws {
        guard ok else { throw Failure(line: line) }
        count += 1
    }

    static func main() throws {
        try layoutChecks()
        try bufferChecks()
        try streamChecks()
        try peerChecks()
        print("ScreenShareCaptureCheck passed \(count) offline checks")
    }

    private static func layoutChecks() throws {
        try check(ScreenVideoLayout(screenWidth: 0, screenHeight: 10) == nil)
        try check(ScreenVideoLayout(screenWidth: 10, screenHeight: -1) == nil)
        guard var tablet = ScreenVideoLayout(screenWidth: 2048, screenHeight: 1536),
              var phone = ScreenVideoLayout(screenWidth: 1080, screenHeight: 1920),
              let small = ScreenVideoLayout(screenWidth: 501, screenHeight: 701)
        else { throw Failure(line: #line) }
        try check(small.videoWidth == 500 && small.videoHeight == 700)
        for width in [1440, 1536] {
            let layout = ScreenVideoLayout(screenWidth: width, screenHeight: 900)
            try check(layout?.videoWidth == width && layout?.videoHeight == 900)
        }
        try check(tablet.videoWidth == 1536 && tablet.videoHeight == 1152)
        try check(tablet.contentRect == CGRect(x: 0, y: 0, width: 1536, height: 1152))
        let portrait = tablet.contentRect(forScreenWidth: 1536, height: 2048)
        try check(portrait == CGRect(x: 336, y: 0, width: 864, height: 1152))
        try check(tablet.videoWidth == 1536 && tablet.videoHeight == 1152)
        let point = tablet.normalize(videoX: 552, videoY: 576)
        try check(point?.x == 0.25 && point?.y == 0.5)
        try check(tablet.normalize(videoX: 336, videoY: 0)?.x == 0)
        for x: Double in [-1, 335.99, 1200, 1536, .nan, .infinity] {
            try check(tablet.normalize(videoX: x, videoY: 100) == nil)
        }
        try check(tablet.normalize(videoX: 500, videoY: 1152) == nil)
        try check(tablet.normalize(videoX: 500, videoY: -.infinity) == nil)
        try check(phone.videoWidth == 864 && phone.videoHeight == 1536)
        let landscape = phone.contentRect(forScreenWidth: 1920, height: 1080)
        try check(landscape == CGRect(x: 0, y: 525, width: 864, height: 486))
        try check(phone.normalize(videoX: 432, videoY: 524.99) == nil)
        try check(phone.normalize(videoX: 432, videoY: 1011) == nil)
        try check(phone.normalize(videoX: 432, videoY: 768)?.y == 0.5)
        phone.contentRect(forScreenWidth: 1080, height: 1920)
        try check(phone.normalize(videoX: 0, videoY: 0)?.y == 0)
        phone.contentRect(forScreenWidth: 0, height: 0)
        try check(phone.normalize(videoX: 0, videoY: 0) == nil)

        guard var phone1206x2622 = ScreenVideoLayout(screenWidth: 1206, screenHeight: 2622),
              let phone1179x2556 = ScreenVideoLayout(screenWidth: 1179, screenHeight: 2556)
        else { throw Failure(line: #line) }
        try check(phone1206x2622.videoWidth == 706 && phone1206x2622.videoHeight == 1536)
        try check(phone1206x2622.videoWidth.isMultiple(of: 2) && phone1206x2622.videoHeight.isMultiple(of: 2))
        try check(phone1179x2556.videoWidth == 708 && phone1179x2556.videoHeight == 1536)
        try check(phone1179x2556.videoWidth.isMultiple(of: 2) && phone1179x2556.videoHeight.isMultiple(of: 2))
        let expectedPortraitHeight = 2622.0 * (706.0 / 1206.0)
        let expectedPortraitY = (1536.0 - expectedPortraitHeight) / 2.0
        try check(phone1206x2622.contentRect.minX == 0 && phone1206x2622.contentRect.width == 706)
        try check(abs(phone1206x2622.contentRect.height - expectedPortraitHeight) < 1e-9)
        try check(abs(phone1206x2622.contentRect.minY - expectedPortraitY) < 1e-9)
        let topLeft = phone1206x2622.normalize(videoX: phone1206x2622.contentRect.minX, videoY: phone1206x2622.contentRect.minY)
        try check(topLeft?.x == 0 && topLeft?.y == 0)
        guard let center = phone1206x2622.normalize(videoX: 353, videoY: 768) else { throw Failure(line: #line) }
        try check(abs(center.x - 0.5) < 1e-12 && abs(center.y - 0.5) < 1e-12)
        guard let leftEdge = phone1206x2622.normalize(videoX: 0, videoY: 768),
              let rightEdge = phone1206x2622.normalize(videoX: 705, videoY: 768),
              let topEdge = phone1206x2622.normalize(videoX: 353, videoY: 1),
              let bottomEdge = phone1206x2622.normalize(videoX: 353, videoY: 1535)
        else { throw Failure(line: #line) }
        try check(leftEdge.x == 0 && abs(leftEdge.y - 0.5) < 1e-12)
        try check(abs(rightEdge.x - 705.0 / 706.0) < 1e-12 && abs(rightEdge.y - 0.5) < 1e-12)
        try check(abs(topEdge.x - 0.5) < 1e-12 && topEdge.y > 0 && topEdge.y < 0.001)
        try check(abs(bottomEdge.x - 0.5) < 1e-12 && bottomEdge.y > 0.999 && bottomEdge.y < 1)
        for badX: Double in [-1, 706, .nan, .infinity, -.infinity] {
            try check(phone1206x2622.normalize(videoX: badX, videoY: 768) == nil)
        }
        for badY: Double in [-1, 0, 1535.5, 1536, .nan, .infinity, -.infinity] {
            try check(phone1206x2622.normalize(videoX: 353, videoY: badY) == nil)
        }
        guard let phone1179x2556Center = phone1179x2556.normalize(videoX: 354, videoY: 768) else { throw Failure(line: #line) }
        try check(abs(phone1179x2556Center.x - 0.5) < 1e-12 && abs(phone1179x2556Center.y - 0.5) < 1e-12)

        let rotated = phone1206x2622.contentRect(forScreenWidth: 2622, height: 1206)
        let expectedLandscapeHeight = 1206.0 * (706.0 / 2622.0)
        let expectedLandscapeY = (1536.0 - expectedLandscapeHeight) / 2.0
        try check(phone1206x2622.videoWidth == 706 && phone1206x2622.videoHeight == 1536)
        try check(rotated.minX == 0 && rotated.width == 706)
        try check(abs(rotated.height - expectedLandscapeHeight) < 1e-9)
        try check(abs(rotated.minY - expectedLandscapeY) < 1e-9)
        guard let rotatedTopLeft = phone1206x2622.normalize(videoX: rotated.minX, videoY: rotated.minY),
              let rotatedCenter = phone1206x2622.normalize(videoX: 353, videoY: 768),
              let rotatedBottomRight = phone1206x2622.normalize(videoX: 705, videoY: 930)
        else { throw Failure(line: #line) }
        try check(rotatedTopLeft.x == 0 && rotatedTopLeft.y == 0)
        try check(abs(rotatedCenter.x - 0.5) < 1e-12 && abs(rotatedCenter.y - 0.5) < 1e-12)
        try check(rotatedBottomRight.x > 0.99 && rotatedBottomRight.y > 0.99)
        for paddedY: Double in [0, 300, 605.6, 930.4, 1200, 1535] {
            try check(phone1206x2622.normalize(videoX: 353, videoY: paddedY) == nil)
        }
        let restored = phone1206x2622.contentRect(forScreenWidth: 1206, height: 2622)
        try check(abs(restored.height - expectedPortraitHeight) < 1e-9 && abs(restored.minY - expectedPortraitY) < 1e-9)
    }

    private static func bufferChecks() throws {
        var time = ContinuousClock.now
        var sent: [Int] = []
        let buffer = ScreenFrameBuffer<Int>(now: { time }) { sent.append($0) }
        buffer.capture(1, at: time)
        try check(sent.isEmpty)
        buffer.sendIfDue()
        try check(sent == [1])
        time += .milliseconds(41)
        buffer.capture(2, at: time)
        buffer.sendIfDue()
        try check(sent == [1])
        time += .milliseconds(1)
        buffer.capture(3, at: time)
        buffer.sendIfDue()
        try check(sent == [1, 3])
        time += .milliseconds(999)
        buffer.sendIfDue()
        try check(sent == [1, 3])
        time += .milliseconds(1)
        buffer.sendIfDue()
        try check(sent == [1, 3, 3])
        let old = time
        buffer.discardFrames()
        try check(buffer.lastFrame == nil)
        time += .seconds(2)
        buffer.capture(4, at: old)
        buffer.sendIfDue()
        try check(sent == [1, 3, 3])

        buffer.capture(5, at: time)
        buffer.discardFrames()
        time += .seconds(2)
        buffer.sendIfDue()
        try check(buffer.lastFrame == nil && sent == [1, 3, 3])
        try check(buffer.capture(7, at: time))
        try check(!buffer.capture(6, at: time - .milliseconds(1)))
        buffer.sendIfDue()
        try check(buffer.lastFrame == 7 && sent == [1, 3, 3, 7])
        time += .seconds(1)
        sent.removeAll()
        for frame in 0..<1000 {
            time += .milliseconds(1)
            buffer.capture(frame, at: time)
            buffer.sendIfDue()
        }
        try check(sent.count == 24 && sent.first == 0 && sent.last == 966)
        buffer.discardFrames()
        time += .seconds(1)
        buffer.sendIfDue()
        try check(sent.count == 24 && buffer.lastFrame == nil)
    }

    private static func streamChecks() throws {
        #if !canImport(ScreenCaptureKit) || !os(iOS)
        do {
            try ScreenShareCapture.requireSupport()
            throw Failure(line: #line)
        } catch ScreenShareError.unsupportedOS {
            count += 1
        }
        #endif
        try ScreenShareSelection.validate(fullScreen: true, microphoneEnabled: true)
        for (screen, mic) in [(true, false), (false, true), (false, false)] {
            do {
                try ScreenShareSelection.validate(fullScreen: screen, microphoneEnabled: mic)
                throw Failure(line: #line)
            } catch let error as ScreenShareError {
                try check(error == (screen ? .microphoneRequired : .fullScreenRequired))
            }
        }
        let start = ContinuousClock.now
        var watchdog = ScreenOutputWatchdog(start: start)
        try check(!watchdog.expired(at: start + .milliseconds(11999), ready: false))
        try check(watchdog.expired(at: start + .seconds(12), ready: false))
        try check(watchdog.missingStage(ready: false) == "first_screen+first_mic")
        watchdog.screen = start + .seconds(2)
        try check(watchdog.missingStage(ready: false) == "first_mic")
        watchdog.microphone = start + .seconds(3)
        try check(!watchdog.expired(at: start + .seconds(22), ready: true))
        try check(watchdog.expired(at: start + .seconds(23), ready: true))
        try check(watchdog.missingStage(ready: true) == "mic_silence")
        let dims = ScreenShareCapture.streamDimensions(width: 2752, height: 2064)
        try check(dims?.width == 1536 && dims?.height == 1152)
        let smallDims = ScreenShareCapture.streamDimensions(width: 1001, height: 801)
        try check(smallDims?.width == 1000 && smallDims?.height == 800)
        let full = CGRect(x: 0, y: 0, width: 2316, height: 1512)
        let portraitFull = CGRect(x: 0, y: 0, width: 1512, height: 2316)
        try check(ScreenFrameGeometry.resolvedBounds(extent: full, contentRect: CGRect(x: 0, y: 0, width: 1158, height: 756), scaleFactor: 2) == full)
        try check(ScreenFrameGeometry.resolvedBounds(extent: full, contentRect: full, scaleFactor: 2) == full)
        try check(ScreenFrameGeometry.resolvedBounds(extent: full, contentRect: portraitFull, scaleFactor: 2) == full)
        try check(ScreenFrameGeometry.resolvedBounds(extent: portraitFull, contentRect: CGRect(x: 0, y: 0, width: 1158, height: 756), scaleFactor: 2) == portraitFull)
        try check(ScreenFrameGeometry.resolvedBounds(extent: full, contentRect: nil, scaleFactor: 2) == full)
        try check(ScreenFrameGeometry.uprightSize(for: CGSize(width: 1512, height: 2316), orientationRawValue: 6) == CGSize(width: 2316, height: 1512))
        try check(ScreenFrameGeometry.uprightSize(for: CGSize(width: 1512, height: 2316), orientationRawValue: 8) == CGSize(width: 2316, height: 1512))
        try check(ScreenFrameGeometry.uprightSize(for: CGSize(width: 1512, height: 2316), orientationRawValue: 1) == CGSize(width: 1512, height: 2316))
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 1512, height: 2316), screenSize: CGSize(width: 1158, height: 756), interfaceOrientationRawValue: 3) == 8)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 1512, height: 2316), screenSize: CGSize(width: 1158, height: 756), interfaceOrientationRawValue: 4) == 6)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 1512, height: 2316), screenSize: CGSize(width: 756, height: 1158), interfaceOrientationRawValue: 1) == 1)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 1512, height: 2316), screenSize: CGSize(width: 756, height: 1158), interfaceOrientationRawValue: 2) == 3)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 2752, height: 2064), screenSize: CGSize(width: 1376, height: 1032), interfaceOrientationRawValue: 3) == 1)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 2752, height: 2064), screenSize: CGSize(width: 1376, height: 1032), interfaceOrientationRawValue: 4) == 3)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 2752, height: 2064), screenSize: CGSize(width: 1032, height: 1376), interfaceOrientationRawValue: 1) == 6)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: CGSize(width: 2752, height: 2064), screenSize: CGSize(width: 1032, height: 1376), interfaceOrientationRawValue: 2) == 8)

        let phone1206x2622Dims = ScreenShareCapture.streamDimensions(width: 1206, height: 2622)
        try check(phone1206x2622Dims?.width == 706 && phone1206x2622Dims?.height == 1536)
        let phone1179x2556Dims = ScreenShareCapture.streamDimensions(width: 1179, height: 2556)
        try check(phone1179x2556Dims?.width == 708 && phone1179x2556Dims?.height == 1536)

        let proExtent = CGRect(x: 0, y: 0, width: 1206, height: 2622)
        try check(ScreenFrameGeometry.resolvedBounds(extent: proExtent, contentRect: CGRect(x: 0, y: 0, width: 402, height: 874), scaleFactor: 3) == proExtent)
        try check(ScreenFrameGeometry.resolvedBounds(extent: proExtent, contentRect: CGRect(x: 0, y: 100, width: 402, height: 774), scaleFactor: 3) == CGRect(x: 0, y: 0, width: 1206, height: 2322))
        try check(ScreenFrameGeometry.resolvedBounds(extent: proExtent, contentRect: proExtent, scaleFactor: 3) == proExtent)
        try check(ScreenFrameGeometry.resolvedBounds(extent: proExtent, contentRect: CGRect(x: 0, y: 0, width: 874, height: 402), scaleFactor: 3) == proExtent)
        try check(ScreenFrameGeometry.resolvedBounds(extent: proExtent, contentRect: CGRect(x: 0, y: 0, width: 2622, height: 1206), scaleFactor: 3) == proExtent)
        try check(ScreenFrameGeometry.resolvedBounds(extent: proExtent, contentRect: nil, scaleFactor: 3) == proExtent)

        let stdExtent = CGRect(x: 0, y: 0, width: 1179, height: 2556)
        try check(ScreenFrameGeometry.resolvedBounds(extent: stdExtent, contentRect: CGRect(x: 0, y: 0, width: 393, height: 852), scaleFactor: 3) == stdExtent)
        try check(ScreenFrameGeometry.resolvedBounds(extent: stdExtent, contentRect: stdExtent, scaleFactor: 3) == stdExtent)
        try check(ScreenFrameGeometry.resolvedBounds(extent: stdExtent, contentRect: CGRect(x: 0, y: 0, width: 852, height: 393), scaleFactor: 3) == stdExtent)
        try check(ScreenFrameGeometry.resolvedBounds(extent: stdExtent, contentRect: nil, scaleFactor: 3) == stdExtent)

        let proBuffer = CGSize(width: 1206, height: 2622)
        try check(ScreenFrameGeometry.uprightSize(for: proBuffer, orientationRawValue: 1) == proBuffer)
        try check(ScreenFrameGeometry.uprightSize(for: proBuffer, orientationRawValue: 3) == proBuffer)
        try check(ScreenFrameGeometry.uprightSize(for: proBuffer, orientationRawValue: 6) == CGSize(width: 2622, height: 1206))
        try check(ScreenFrameGeometry.uprightSize(for: proBuffer, orientationRawValue: 8) == CGSize(width: 2622, height: 1206))

        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: proBuffer, screenSize: CGSize(width: 402, height: 874), interfaceOrientationRawValue: 1) == 1)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: proBuffer, screenSize: CGSize(width: 402, height: 874), interfaceOrientationRawValue: 2) == 3)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: proBuffer, screenSize: CGSize(width: 874, height: 402), interfaceOrientationRawValue: 3) == 8)
        try check(ScreenFrameGeometry.fallbackOrientation(bufferSize: proBuffer, screenSize: CGSize(width: 874, height: 402), interfaceOrientationRawValue: 4) == 6)
    }

    private static func peerChecks() throws {
        let audio = WebRTCPeerConfig()
        try check(audio.audioOnly && !audio.allowVideoTrack && !audio.allowScreenTrack)
        let video = WebRTCPeerConfig(allowVideoTrack: true)
        try check(!video.audioOnly && video.allowVideoTrack && !video.allowScreenTrack)
        let screen = WebRTCPeerConfig(allowVideoTrack: true, allowScreenTrack: true)
        try check(!screen.audioOnly && screen.allowVideoTrack && screen.allowScreenTrack)
        let custom = try WebRTCPeerConfig(allowVideoTrack: true, allowScreenTrack: true,
                                          dataChannelLabel: "events", iceServers: ["stun:example.org"])
        try check(!custom.audioOnly && custom.allowScreenTrack && custom.dataChannelLabel == "events")
        try check(!WebRTCPeerConfig(allowScreenTrack: true).allowScreenTrack)
        let answer = "v=0\r\nm=audio 9 RTP/AVP 111\r\na=sendrecv\r\nm=video 9 RTP/AVP 96\r\n"
        try check(audio.acceptsAnswer(answer + "a=recvonly"))
        try check(screen.acceptsAnswer(answer + "a=recvonly"))
        try check(screen.acceptsAnswer(answer + "a=sendrecv"))
        try check(screen.acceptsAnswer(answer + "a=sendonly"))
        try check(screen.acceptsAnswer(answer))
        let base = ContinuousClock.now
        let lateArrival = base + .milliseconds(10)
        guard let displayed = ScreenFrameClock.capturedInstant(
            displayTicks: 100_000_000, nowTicks: 140_000_000, numer: 1, denom: 1, at: lateArrival
        ) else { throw Failure(line: #line) }
        try check(displayed <= base)
        try check(ScreenFrameClock.capturedInstant(displayTicks: 0, nowTicks: 100, numer: 1, denom: 1, at: lateArrival) == nil)
        try check(ScreenFrameClock.capturedInstant(displayTicks: 150, nowTicks: 140, numer: 1, denom: 1, at: lateArrival) == lateArrival)
        let clock = ScreenFrameBuffer<Int>(now: { base }, send: { _ in })
        clock.discardFrames()
        try check(!clock.capture(1, at: displayed))
        let delayedArrival = base + .milliseconds(20)
        guard let capturedAfterDiscard = ScreenFrameClock.capturedInstant(
            displayTicks: 150_000_000, nowTicks: 160_000_000, numer: 1, denom: 1, at: delayedArrival
        ) else { throw Failure(line: #line) }
        try check(capturedAfterDiscard > base)
        try check(clock.capture(2, at: capturedAfterDiscard))
    }
}
