import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

enum ScreenFrameGeometry {
    static func resolvedBounds(extent: CGRect, contentRect: CGRect?, scaleFactor: CGFloat) -> CGRect {
        guard !extent.isEmpty else { return .zero }
        guard let rect = contentRect, !rect.isEmpty else { return extent }
        let tolerance = extent.insetBy(dx: -2, dy: -2)
        if scaleFactor.isFinite, scaleFactor > 1 {
            let scaled = CGRect(
                x: rect.minX * scaleFactor,
                y: extent.height - rect.maxY * scaleFactor,
                width: rect.width * scaleFactor,
                height: rect.height * scaleFactor
            ).integral
            if tolerance.contains(scaled) {
                let clipped = scaled.intersection(extent)
                if !clipped.isEmpty { return clipped }
            }
            return extent
        }
        let unscaled = CGRect(
            x: rect.minX,
            y: extent.height - rect.maxY,
            width: rect.width,
            height: rect.height
        ).integral
        if tolerance.contains(unscaled) {
            let clipped = unscaled.intersection(extent)
            if !clipped.isEmpty { return clipped }
        }
        return extent
    }

    static func uprightSize(for size: CGSize, orientationRawValue: UInt32?) -> CGSize {
        guard let raw = orientationRawValue, (5...8).contains(raw) else { return size }
        return CGSize(width: size.height, height: size.width)
    }

    static func fallbackOrientation(
        bufferSize: CGSize, screenSize: CGSize, interfaceOrientationRawValue: Int
    ) -> UInt32 {
        let bufferWide = bufferSize.width > bufferSize.height
        let screenWide = screenSize.width > screenSize.height
        guard bufferWide != screenWide else {
            if bufferWide {
                return interfaceOrientationRawValue == 4 ? 3 : 1
            }
            return interfaceOrientationRawValue == 2 ? 3 : 1
        }
        if bufferWide {
            switch interfaceOrientationRawValue {
            case 2: return 8
            case 1: return 6
            default: return 6
            }
        }
        switch interfaceOrientationRawValue {
        case 3: return 8
        case 4: return 6
        default: return 6
        }
    }
}

enum ScreenFrameClock {
    static func capturedInstant(
        displayTicks: UInt64, nowTicks: UInt64, numer: UInt32, denom: UInt32,
        at arrival: ContinuousClock.Instant
    ) -> ContinuousClock.Instant? {
        guard displayTicks > 0, numer > 0, denom > 0 else { return nil }
        if displayTicks >= nowTicks { return arrival }
        let delta = nowTicks - displayTicks
        let (product, overflow) = delta.multipliedReportingOverflow(by: UInt64(numer))
        guard !overflow else { return nil }
        let ageNs = product / UInt64(denom)
        guard ageNs <= UInt64(Int64.max) else { return nil }
        return arrival - .nanoseconds(Int64(ageNs))
    }
}

struct ScreenVideoLayout: Sendable, Equatable {
    let videoWidth: Int
    let videoHeight: Int
    private(set) var contentRect: CGRect

    init?(screenWidth: Int, screenHeight: Int) {
        guard screenWidth > 0, screenHeight > 0 else { return nil }
        let longest = max(screenWidth, screenHeight)
        func even(_ length: Int) -> Int {
            let scaled = longest > 1536 ? Double(length) / Double(longest) * 1536 : Double(length)
            return max(2, Int(scaled / 2) * 2)
        }
        videoWidth = even(screenWidth)
        videoHeight = even(screenHeight)
        contentRect = .zero
        contentRect(forScreenWidth: screenWidth, height: screenHeight)
    }

    @discardableResult
    mutating func contentRect(forScreenWidth width: Int, height: Int) -> CGRect {
        guard width > 0, height > 0 else {
            contentRect = .zero
            return .zero
        }
        let scale = min(Double(videoWidth) / Double(width), Double(videoHeight) / Double(height))
        let w = min(Double(videoWidth), Double(width) * scale)
        let h = min(Double(videoHeight), Double(height) * scale)
        contentRect = CGRect(x: (Double(videoWidth) - w) / 2, y: (Double(videoHeight) - h) / 2,
                             width: w, height: h)
        return contentRect
    }

    func normalize(videoX: Double, videoY: Double) -> (x: Double, y: Double)? {
        let rect = contentRect
        guard videoX.isFinite, videoY.isFinite,
              videoX >= rect.minX, videoX < rect.maxX,
              videoY >= rect.minY, videoY < rect.maxY else { return nil }
        return ((videoX - rect.minX) / rect.width, (videoY - rect.minY) / rect.height)
    }
}

@MainActor
final class ScreenFrameBuffer<Frame> {
    typealias Instant = ContinuousClock.Instant
    private let now: () -> Instant
    private let send: (Frame) -> Void
    private var pending: Frame?
    private var invalidatedAt: Instant?
    private var latestCapture: Instant?
    private var lastSent: Instant?
    private(set) var lastFrame: Frame?

    init(now: @escaping () -> Instant = { .now },
         send: @escaping (Frame) -> Void) {
        self.now = now
        self.send = send
    }

    func discardFrames() {
        invalidatedAt = now()
        pending = nil
        lastFrame = nil
    }

    @discardableResult
    func capture(_ frame: Frame, at instant: Instant) -> Bool {
        if let invalidatedAt, instant <= invalidatedAt { return false }
        if let latestCapture, instant < latestCapture { return false }
        latestCapture = instant
        pending = frame
        return true
    }

    func sendIfDue() {
        guard !Task.isCancelled else { return }
        let time = now()
        guard let frame = pending else {
            if let lastFrame, let lastSent, time - lastSent >= .seconds(1) {
                self.lastSent = time
                send(lastFrame)
            }
            return
        }
        if let lastSent, time - lastSent < .seconds(1) / 24 { return }
        pending = nil
        lastFrame = frame
        lastSent = time
        send(frame)
    }
}

enum ScreenShareError: Error, Sendable, Equatable {
    case unsupportedOS, microphoneDenied, fullScreenRequired, microphoneRequired
    case cancelled, captureFailed, stopped, outputTimeout
}

struct ScreenShareSelection {
    static func validate(fullScreen: Bool, microphoneEnabled: Bool) throws {
        guard fullScreen else { throw ScreenShareError.fullScreenRequired }
        guard microphoneEnabled else { throw ScreenShareError.microphoneRequired }
    }
}

struct ScreenOutputWatchdog {
    typealias Instant = ContinuousClock.Instant
    static let startupTimeout: Duration = .seconds(12)
    static let microphoneTimeout: Duration = .seconds(20)
    let start: Instant
    var screen: Instant?
    var microphone: Instant?

    init(start: Instant) {
        self.start = start
    }

    func expired(at instant: Instant, ready: Bool) -> Bool {
        if !ready {
            return instant - start >= Self.startupTimeout
        }
        return instant - (microphone ?? start) >= Self.microphoneTimeout
    }

    func missingStage(ready: Bool) -> String {
        if ready { return "mic_silence" }
        if screen == nil && microphone == nil { return "first_screen+first_mic" }
        if screen == nil { return "first_screen" }
        if microphone == nil { return "first_mic" }
        return "startup"
    }
}

enum ScreenSettle {
    static let interval: Duration = .milliseconds(200)
    static let limit: Duration = .seconds(1)
    static let switchLimit: Duration = .milliseconds(2500)
    static let cellDifference = 8
    static let movingCells = 5
    static let switchedPercent = 10
}

struct ScreenPicture: Sendable, Equatable {
    static let cellSize = 32
    private static let sampleStep = 4
    let cells: [UInt8]

    init(cells: [UInt8]) { self.cells = cells }

    init?(bgra base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var cells: [UInt8] = []
        for top in stride(from: 0, to: height, by: Self.cellSize) {
            for left in stride(from: 0, to: width, by: Self.cellSize) {
                var sum = 0
                var count = 0
                for y in stride(from: top, to: min(top + Self.cellSize, height), by: Self.sampleStep) {
                    for x in stride(from: left, to: min(left + Self.cellSize, width), by: Self.sampleStep) {
                        let pixel = pixels + y * bytesPerRow + x * 4
                        sum += (Int(pixel[0]) + 2 * Int(pixel[1]) + Int(pixel[2])) / 4
                        count += 1
                    }
                }
                cells.append(UInt8(sum / count))
            }
        }
        self.cells = cells
    }

    var isAllBlack: Bool { cells.allSatisfy { $0 == 0 } }

    func changedCells(from other: Self) -> Int {
        guard cells.count == other.cells.count else { return max(cells.count, other.cells.count) }
        return zip(cells, other.cells).count { abs(Int($0) - Int($1)) > ScreenSettle.cellDifference }
    }
}

struct FrontApp: Sendable, Equatable {
    let pid: Int?
    let isMobileDesk: Bool

    func isSame(as other: Self) -> Bool {
        if let pid, let otherPID = other.pid { return pid == otherPID }
        return isMobileDesk == other.isMobileDesk
    }
}

struct ScreenLook: Sendable, Equatable {
    let front: FrontApp
    let picture: ScreenPicture?

    func isStill(since last: Self) -> Bool {
        guard let picture, let old = last.picture else { return false }
        return front.isSame(as: last.front) && picture.changedCells(from: old) < ScreenSettle.movingCells
    }
}

struct LastAction: Sendable {
    let before: ScreenLook?
    let opensApp: Bool
    let completed: ContinuousClock.Instant

    var limit: Duration { opensApp ? ScreenSettle.switchLimit : ScreenSettle.limit }

    func switchesApp(to look: ScreenLook) -> Bool {
        opensApp || before.map { !$0.front.isSame(as: look.front) } == true
    }

    func tookEffect(in look: ScreenLook) -> Bool {
        guard let before, let old = before.picture, let picture = look.picture else { return true }
        let changed = picture.changedCells(from: old)
        guard switchesApp(to: look) else { return changed >= ScreenSettle.movingCells }
        return changed * 100 >= picture.cells.count * ScreenSettle.switchedPercent
            && !(before.front.isMobileDesk && look.front.isSame(as: before.front))
    }
}

struct ScreenSnapshot: Sendable {
    let bytes: Data
    let info: ScreenFrameInfo
    let look: ScreenLook
    let settled: Bool
}

@MainActor
protocol ScreenShareSession: AnyObject {
    var layout: ScreenVideoLayout? { get }
    var currentFrameInfo: ScreenFrameInfo? { get }
    var currentPicture: ScreenPicture? { get }
    func currentJPEG() -> Data?
    func discardFrames()
    func resendCurrentFrame()
    func stop()
}

extension ScreenShareSession {
    var currentFrameInfo: ScreenFrameInfo? { nil }
    var currentPicture: ScreenPicture? { nil }
    func currentJPEG() -> Data? { nil }

    func look(frontApp: @MainActor () async -> FrontApp) async -> ScreenLook {
        let front = await frontApp()
        return .init(front: front, picture: currentPicture)
    }

    func snapshot(
        after action: LastAction?,
        frontApp: @MainActor () async -> FrontApp,
        now: @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0, clock: .continuous) }
    ) async throws -> ScreenSnapshot {
        func encode(_ look: ScreenLook, settled: Bool) throws -> ScreenSnapshot {
            guard let info = currentFrameInfo, let bytes = currentJPEG() else { throw ScreenShareError.captureFailed }
            return .init(bytes: bytes, info: info, look: look, settled: settled)
        }
        let start = now()
        var last: ScreenLook?
        while true {
            try Task.checkCancellation()
            let look = await look(frontApp: frontApp)
            guard let action else { return try encode(look, settled: true) }
            let time = now()
            let still = last.map(look.isStill) == true
            let switches = action.switchesApp(to: look)
            let waited = (action.opensApp || !switches) && time - action.completed >= action.limit
            if still, waited || action.tookEffect(in: look) { return try encode(look, settled: true) }
            let deadline = start + (switches ? ScreenSettle.switchLimit : ScreenSettle.limit)
            guard time < deadline else { return try encode(look, settled: still) }
            last = look
            try await sleep(ScreenSettle.interval)
        }
    }
    func resendCurrentFrame() {}
}

struct ScreenFrameInfo: Sendable {
    let layout: ScreenVideoLayout
    let capturedAt: ContinuousClock.Instant
    let ntpMilliseconds: Int64
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    let renderMilliseconds: Int
    let isAllBlack: Bool
    #endif

    init(layout: ScreenVideoLayout, capturedAt: ContinuousClock.Instant,
         renderMilliseconds: Int = 0, isAllBlack: Bool = false) {
        self.layout = layout
        self.capturedAt = capturedAt
        let age = capturedAt.duration(to: .now).components
        let now = Int64((Date().timeIntervalSince1970 + 2_208_988_800) * 1000)
        ntpMilliseconds = now - age.seconds * 1000 - age.attoseconds / 1_000_000_000_000_000
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        self.renderMilliseconds = renderMilliseconds
        self.isAllBlack = isAllBlack
        #else
        _ = renderMilliseconds
        _ = isAllBlack
        #endif
    }
}

enum ScreenShareCapture {
    struct Callbacks {
        let ready: @MainActor (ScreenVideoLayout) -> Void
        let sent: @MainActor (ScreenFrameInfo) -> Void
        let ended: @MainActor (ScreenShareError) -> Void
        let diagnostic: @MainActor (String) -> Void

        init(
            ready: @escaping @MainActor (ScreenVideoLayout) -> Void,
            sent: @escaping @MainActor (ScreenFrameInfo) -> Void,
            ended: @escaping @MainActor (ScreenShareError) -> Void,
            diagnostic: @escaping @MainActor (String) -> Void = { _ in }
        ) {
            self.ready = ready
            self.sent = sent
            self.ended = ended
            self.diagnostic = diagnostic
        }
    }

    typealias Start = @MainActor (Callbacks) async throws -> any ScreenShareSession

    static func streamDimensions(width: Double, height: Double, maxLongEdge: Int = 1536) -> (width: Int, height: Int)? {
        guard width.isFinite, height.isFinite, width > 0, height > 0, maxLongEdge >= 2 else { return nil }
        let longest = max(width, height)
        let scale = longest > Double(maxLongEdge) ? Double(maxLongEdge) / longest : 1
        func even(_ value: Double) -> Int {
            max(2, Int((value * scale) / 2) * 2)
        }
        return (even(width), even(height))
    }

    static var isSupported: Bool {
        #if canImport(ScreenCaptureKit) && os(iOS)
        if #available(iOS 27.0, *) { return true }
        #endif
        return false
    }

    static func requireSupport() throws {
        guard isSupported else { throw ScreenShareError.unsupportedOS }
    }
}

#if os(iOS)
import AVFAudio
import CoreMedia
import CoreVideo
import ImageIO

enum PlaceholderVideoFrame {
    static let width = 1280
    static let height = 960

    static func makeSolidPixelBuffer() -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        var output: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &output
        )
        guard status == kCVReturnSuccess, let buffer = output else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(
                data: base, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.setFillColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}

extension ScreenShareCapture {
    @MainActor
    static func start(
        video: @escaping @MainActor (CVPixelBuffer, ScreenFrameInfo) -> Void,
        microphone: @escaping @Sendable (CMSampleBuffer) -> Void,
        onReady: @escaping @MainActor (ScreenVideoLayout) -> Void,
        onEnd: @escaping @MainActor (ScreenShareError) -> Void,
        onDiagnostic: @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> any ScreenShareSession {
        #if canImport(ScreenCaptureKit)
        if #available(iOS 27.0, *) {
            guard await AVAudioApplication.requestRecordPermission() else {
                onDiagnostic("stage=mic_permission err=denied scr=0 mic=0")
                throw ScreenShareError.microphoneDenied
            }
            try Task.checkCancellation()
            let session = ScreenKitSession(video: video, microphone: microphone,
                                           onReady: onReady, onEnd: onEnd, onDiagnostic: onDiagnostic)
            do {
                try session.activateAudioSession()
            } catch {
                onDiagnostic(session.formatDiagnostic(stage: "audio_session_pre", error: error))
                throw ScreenShareError.captureFailed
            }
            session.present()
            return session
        }
        #endif
        throw ScreenShareError.unsupportedOS
    }

    #if canImport(WebRTC)
    @MainActor
    static func start(peer: WebRTCPeerAdapter,
                      onReady: @escaping @MainActor (ScreenVideoLayout) -> Void,
                      onEnd: @escaping @MainActor (ScreenShareError) -> Void,
                      onDiagnostic: @escaping @MainActor (String) -> Void = { _ in }) async throws -> any ScreenShareSession {
        try requireSupport()
        guard peer.config.allowScreenTrack else { throw ScreenShareError.captureFailed }
        return try await start(video: { pixels, _ in _ = peer.videoInput.send(pixels) },
                               microphone: { peer.externalMicrophone.inject($0) },
                               onReady: onReady, onEnd: onEnd, onDiagnostic: onDiagnostic)
    }
    #endif
}
#endif

#if canImport(ScreenCaptureKit) && os(iOS)
@preconcurrency import ScreenCaptureKit
import CoreImage
import UIKit

private extension ScreenPicture {
    init?(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        self.init(bgra: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
    }
}

@available(iOS 27.0, *)
@MainActor
private final class ScreenKitSession: NSObject, ScreenShareSession, SCContentSharingPickerObserver,
                                      SCStreamOutput, SCStreamDelegate {
    private struct Frame {
        let pixels: CVPixelBuffer
        let info: ScreenFrameInfo
    }

    private struct Sample: @unchecked Sendable {
        let buffer: CMSampleBuffer
    }

    private struct Selection: @unchecked Sendable {
        let filter: SCContentFilter
    }

    private let video: @MainActor (CVPixelBuffer, ScreenFrameInfo) -> Void
    private let microphone: @Sendable (CMSampleBuffer) -> Void
    private let onReady: @MainActor (ScreenVideoLayout) -> Void
    private let onEnd: @MainActor (ScreenShareError) -> Void
    private let onDiagnostic: @MainActor (String) -> Void
    private let context = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
    private let picker = SCContentSharingPicker.shared
    private var stream: SCStream?
    private var timer: Task<Void, Never>?
    private var watchdog: ScreenOutputWatchdog?
    private var firstLayout: ScreenVideoLayout?
    var currentFrameInfo: ScreenFrameInfo? { frames.lastFrame?.info }
    var layout: ScreenVideoLayout? { currentFrameInfo?.layout }
    var currentPicture: ScreenPicture? { frames.lastFrame.flatMap { ScreenPicture($0.pixels) } }
    private var receivedMicrophone = false
    private var screenSamples = 0
    private var micSamples = 0
    private var audioOwned = false
    private var ready = false
    private var ended = false
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    private var lastDrop = "none"
    private var lastGeometry = ""
    #endif

    func currentJPEG() -> Data? {
        guard !ended, let frame = frames.lastFrame else { return nil }
        return context.jpegRepresentation(of: CIImage(cvPixelBuffer: frame.pixels),
                                          colorSpace: CGColorSpaceCreateDeviceRGB())
    }

    func resendCurrentFrame() {
        guard !ended, let frame = frames.lastFrame else { return }
        video(frame.pixels, frame.info)
    }
    private lazy var frames = ScreenFrameBuffer<Frame> { [weak self] frame in
        guard let self, !ended else { return }
        guard watchdog?.expired(at: .now, ready: ready) == false else {
            let stage = watchdog?.missingStage(ready: ready) ?? "timeout"
            onDiagnostic(formatDiagnostic(stage: stage))
            finish(.outputTimeout)
            return
        }
        video(frame.pixels, frame.info)
    }

    init(video: @escaping @MainActor (CVPixelBuffer, ScreenFrameInfo) -> Void,
         microphone: @escaping @Sendable (CMSampleBuffer) -> Void,
         onReady: @escaping @MainActor (ScreenVideoLayout) -> Void,
         onEnd: @escaping @MainActor (ScreenShareError) -> Void,
         onDiagnostic: @escaping @MainActor (String) -> Void) {
        self.video = video
        self.microphone = microphone
        self.onReady = onReady
        self.onEnd = onEnd
        self.onDiagnostic = onDiagnostic
    }

    func formatDiagnostic(stage: String, error: (any Error)? = nil) -> String {
        let err: String
        if let error {
            let ns = error as NSError
            err = "\(ns.domain):\(ns.code)"
        } else {
            err = "none"
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        return "stage=\(stage) err=\(err) scr=\(screenSamples) mic=\(micSamples) drop=\(lastDrop)"
        #else
        return "stage=\(stage) err=\(err) scr=\(screenSamples) mic=\(micSamples)"
        #endif
    }

    func present() {
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = true
        picker.defaultConfiguration = config
        picker.add(self)
        picker.isActive = true
        NotificationCenter.default.addObserver(self, selector: #selector(deviceLocked),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        picker.present(using: .display)
    }

    @objc private func deviceLocked() { stop() }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        let selection = Selection(filter: filter)
        Task { @MainActor [weak self] in self?.begin(selection.filter) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in self?.finish(.cancelled) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.onDiagnostic(self.formatDiagnostic(stage: "picker_start", error: error))
            self.finish(.captureFailed)
        }
    }

    func activateAudioSession() throws {
        let audio = AVAudioSession.sharedInstance()
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker]
        #if compiler(>=6.2)
        options.insert(.allowBluetoothHFP)
        #else
        options.insert(.allowBluetooth)
        #endif
        try audio.setCategory(.playAndRecord, mode: .default, options: options)
        try audio.setActive(true)
        AppHaptics.enableDuringRecording(on: audio)
        audioOwned = true
        ScreenShareAudioOwner.shared.setActive(true)
    }

    private func begin(_ filter: SCContentFilter) {
        guard !ended else { return }
        var stage = "validate"
        do {
            try ScreenShareSelection.validate(fullScreen: filter.style == .display,
                                              microphoneEnabled: filter.isMicrophoneEnabled)
            guard stream == nil else { throw ScreenShareError.stopped }
            stage = "audio_session"
            if !audioOwned {
                try activateAudioSession()
            }
            stage = "stream_start"
            let config = SCStreamConfiguration()
            config.capturesAudio = false
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen,
                                       sampleHandlerQueue: DispatchQueue(label: "skydive.screen"))
            try stream.addStreamOutput(self, type: .microphone,
                                       sampleHandlerQueue: DispatchQueue(label: "skydive.microphone"))
            self.stream = stream
            watchdog = ScreenOutputWatchdog(start: .now)
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1) / 24)
                    guard let self, !ended else { return }
                    guard watchdog?.expired(at: .now, ready: ready) == false else {
                        let missing = watchdog?.missingStage(ready: ready) ?? "timeout"
                        onDiagnostic(formatDiagnostic(stage: missing))
                        finish(.outputTimeout)
                        return
                    }
                    if ready { frames.sendIfDue() }
                }
            }
            stream.startCapture { [weak self] error in
                if let error {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.onDiagnostic(self.formatDiagnostic(stage: "stream_start", error: error))
                        self.finish(.captureFailed)
                    }
                }
            }
        } catch let error as ScreenShareError {
            onDiagnostic(formatDiagnostic(stage: stage, error: error))
            finish(error)
        } catch {
            onDiagnostic(formatDiagnostic(stage: stage, error: error))
            finish(.captureFailed)
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let ns = error as NSError
        let isUserStopped = ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.userStopped.rawValue
        Task { @MainActor [weak self] in
            guard let self else { return }
            if isUserStopped {
                self.finish(.stopped)
            } else {
                self.onDiagnostic(self.formatDiagnostic(stage: "stream_stopped", error: error))
                self.finish(.captureFailed)
            }
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of outputType: SCStreamOutputType) {
        let time = ContinuousClock.now
        let nowTicks = mach_absolute_time()
        switch outputType {
        case .screen:
            let sample = Sample(buffer: sampleBuffer)
            Task { @MainActor [weak self] in self?.receiveScreen(sample.buffer, at: time, nowTicks: nowTicks) }
        case .microphone:
            guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer),
                  CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
            let sample = Sample(buffer: sampleBuffer)
            Task { @MainActor [weak self] in
                guard let self, acceptingOutput(at: time) else { return }
                micSamples += 1
                watchdog?.microphone = time
                receivedMicrophone = true
                notifyReady()
                if ready, !ended { microphone(sample.buffer) }
            }
        default:
            break
        }
    }

    private func acceptingOutput(at time: ContinuousClock.Instant) -> Bool {
        guard !ended else { return false }
        if watchdog?.expired(at: time, ready: ready) != false {
            let missing = watchdog?.missingStage(ready: ready) ?? "timeout"
            onDiagnostic(formatDiagnostic(stage: missing))
            finish(.outputTimeout)
            return false
        }
        return true
    }

    private func notifyReady() {
        guard !ready, receivedMicrophone, let firstLayout else { return }
        ready = true
        onReady(firstLayout)
    }

    private func receiveScreen(_ sample: CMSampleBuffer, at time: ContinuousClock.Instant, nowTicks: UInt64) {
        guard acceptingOutput(at: time) else { return }
        screenSamples += 1
        guard CMSampleBufferIsValid(sample),
              let items = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let item = items.first,
              let raw = item[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            lastDrop = "no_attach"
            #endif
            return
        }
        switch status {
        case .idle:
            watchdog?.screen = time
        case .complete:
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else {
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                lastDrop = "no_pixels"
                #endif
                return
            }
            guard let capturedAt = displayInstant(from: item, arrival: time, nowTicks: nowTicks) else {
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                let dt = (item[.displayTime] as? NSNumber)?.uint64Value ?? 0
                lastDrop = "clock(dt:\(dt),now:\(nowTicks))"
                #endif
                return
            }
            guard let frame = render(pixels, metadata: item, capturedAt: capturedAt) else {
                return
            }
            watchdog?.screen = time
            guard frames.capture(frame, at: capturedAt) else {
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                lastDrop = "buf_drop"
                #endif
                return
            }
            if firstLayout == nil { firstLayout = frame.info.layout }
            notifyReady()
        case .stopped:
            stop()
        default:
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            lastDrop = "status:\(status.rawValue)"
            #endif
            break
        }
    }

    private func displayInstant(
        from metadata: [SCStreamFrameInfo: Any], arrival: ContinuousClock.Instant, nowTicks: UInt64
    ) -> ContinuousClock.Instant? {
        guard let raw = metadata[.displayTime] as? NSNumber else { return nil }
        let displayTicks = raw.uint64Value
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS else { return nil }
        return ScreenFrameClock.capturedInstant(
            displayTicks: displayTicks, nowTicks: nowTicks,
            numer: info.numer, denom: info.denom, at: arrival
        )
    }

    private func render(_ pixels: CVPixelBuffer, metadata: [SCStreamFrameInfo: Any],
                        capturedAt: ContinuousClock.Instant) -> Frame? {
        let image = CIImage(cvPixelBuffer: pixels)
        var rawRect: CGRect?
        if let value = metadata[.contentRect] {
            if let native = value as? CGRect {
                rawRect = native
            } else if let fields = value as? NSDictionary,
                      let decoded = CGRect(dictionaryRepresentation: fields as CFDictionary) {
                rawRect = decoded
            }
        }
        let scale = metadata[.scaleFactor] as? CGFloat ?? 1
        let bounds = ScreenFrameGeometry.resolvedBounds(extent: image.extent, contentRect: rawRect, scaleFactor: scale)
        guard !bounds.isEmpty else {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            lastDrop = "bounds_empty"
            #endif
            return nil
        }
        let rawOrientation = (metadata[.videoOrientation] as? NSNumber)?.uint32Value
        let effectiveRaw: UInt32
        if let rawOrientation, rawOrientation != 0 {
            effectiveRaw = rawOrientation
        } else if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let interfaceRaw: Int
            if #available(iOS 26.0, *) {
                interfaceRaw = scene.effectiveGeometry.interfaceOrientation.rawValue
            } else {
                interfaceRaw = scene.interfaceOrientation.rawValue
            }
            effectiveRaw = ScreenFrameGeometry.fallbackOrientation(
                bufferSize: bounds.size, screenSize: scene.screen.bounds.size,
                interfaceOrientationRawValue: interfaceRaw
            )
        } else {
            effectiveRaw = 1
        }
        let orientation = CGImagePropertyOrientation(rawValue: effectiveRaw) ?? .up
        let cropped = image.cropped(to: bounds)
            .transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let oriented = orientation == .up ? cropped : cropped.oriented(orientation)
        let upright = oriented.extent
        guard !upright.isEmpty,
              var current = firstLayout ?? ScreenVideoLayout(screenWidth: Int(upright.width),
                                                             screenHeight: Int(upright.height)) else {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            lastDrop = "layout"
            #endif
            return nil
        }
        let rect = current.contentRect(forScreenWidth: Int(upright.width), height: Int(upright.height))
        guard !rect.isEmpty else {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            lastDrop = "content_rect"
            #endif
            return nil
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let rectText = rawRect.map { "\(Int($0.width))x\(Int($0.height))" } ?? "nil"
        let scaleText = String(format: "%.1f", Double(scale))
        let geo = "px=\(Int(image.extent.width))x\(Int(image.extent.height)) rect=\(rectText) s=\(scaleText) ori=\(rawOrientation ?? 0)->\(effectiveRaw) up=\(Int(upright.width))x\(Int(upright.height)) out=\(current.videoWidth)x\(current.videoHeight) cr=\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width))x\(Int(rect.height))"
        if geo != lastGeometry {
            lastGeometry = geo
            onDiagnostic(geo)
        }
        #endif
        let canvas = CGRect(x: 0, y: 0, width: current.videoWidth, height: current.videoHeight)
        let scaled = oriented
            .transformed(by: CGAffineTransform(translationX: -upright.minX, y: -upright.minY))
            .transformed(by: CGAffineTransform(scaleX: rect.width / upright.width, y: rect.height / upright.height))
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        let composited = scaled.composited(over: CIImage(color: .black).cropped(to: canvas))
        var destination: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, current.videoWidth, current.videoHeight, kCVPixelFormatType_32BGRA,
                                  attributes, &destination) == kCVReturnSuccess, let destination else {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            lastDrop = "pxbuf"
            #endif
            return nil
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let renderStart = ContinuousClock.now
        context.render(composited, to: destination)
        let renderMs = max(0, Int(renderStart.duration(to: .now) / .milliseconds(1)))
        let allBlack = ScreenPicture(destination)?.isAllBlack ?? true
        return Frame(pixels: destination, info: .init(layout: current, capturedAt: capturedAt,
                                                      renderMilliseconds: renderMs, isAllBlack: allBlack))
        #else
        context.render(composited, to: destination)
        return Frame(pixels: destination, info: .init(layout: current, capturedAt: capturedAt))
        #endif
    }

    func discardFrames() {
        frames.discardFrames()
        if !ready { firstLayout = nil }
    }

    func stop() { finish(.stopped) }

    private func finish(_ reason: ScreenShareError) {
        guard !ended else { return }
        ended = true
        discardFrames()
        timer?.cancel()
        timer = nil
        NotificationCenter.default.removeObserver(self)
        picker.remove(self)
        picker.isActive = false
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        if audioOwned {
            audioOwned = false
            ScreenShareAudioOwner.shared.setActive(false)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        onEnd(reason)
    }
}
#endif
