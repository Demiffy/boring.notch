//
//  WindowCapture.swift
//  boringNotch
//
//  An app's main window for demiffy.com/mac's live view: found once, then
//  streamed. ScreenCaptureKit captures a window even when other windows cover it.
//

import AppKit
import CoreImage
import ScreenCaptureKit
import VideoToolbox

enum WindowCapture {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// The app's largest normal window. Listing every window is the expensive
    /// part, so callers reuse the result for a few frames.
    nonisolated static func findWindow(bundleID: String) async throws -> SCWindow {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let windows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0 && $0.frame.width > 120 && $0.frame.height > 80
        }
        // Prefer what's actually on screen (a minimised window can't be captured).
        guard let window = windows.max(by: { score($0) < score($1) }) else {
            throw Failure(errorDescription: "No open window")
        }
        return window
    }

    /// One picture of the app's window, for the MacBook drawn on demiffy.com/mac.
    nonisolated static func picture(bundleID: String) async throws -> Data? {
        let window = try await findWindow(bundleID: bundleID)
        let configuration = SCStreamConfiguration()
        let scale = min(2, 1000 / max(window.frame.width, 1))
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.55])
    }

    private nonisolated static func score(_ window: SCWindow) -> CGFloat {
        window.frame.width * window.frame.height * (window.isOnScreen ? 10 : 1)
    }
}

/// Streams one window to the page: H.264 when the page can decode it (30 a
/// second, a few KB per frame), otherwise JPEGs (12 a second). macOS only hands
/// over a frame when the window changed, so a still window costs nothing.
///
/// Every frame is acknowledged by the page. Only so many may be on their way at
/// once; whatever is captured meanwhile replaces the one waiting, *before* it is
/// encoded, so the picture never falls behind and no encoded frame goes missing.
final class WindowStream: NSObject, SCStreamOutput, @unchecked Sendable {
    private let queue = DispatchQueue(label: "boringNotch.windowStream", qos: .userInteractive)
    private let context = CIContext()
    private let send: @Sendable (Data) -> Void
    private var stream: SCStream?
    private var window: SCWindow?

    // Everything below is only touched on `queue`.
    private var video: Bool
    private var paused = true
    private var latest: CVPixelBuffer?
    private var latestIsNew = false
    private var encoder: H264Encoder?
    private var needsKeyframe = true
    private var inFlight = 0
    private var sentAt: [Date] = []
    private var lastSentAt = Date.distantPast
    private var lastAckAt = Date()
    private var pace = ViewPace()
    private var sharpen: DispatchWorkItem?
    private var sharpenRounds = 0
    private var stats = (frames: 0, bytes: 0, started: Date())

    init(video: Bool, send: @escaping @Sendable (Data) -> Void) {
        self.video = video
        self.send = send
    }

    func start(_ window: SCWindow) async throws {
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: Self.configuration(for: window), delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        self.window = window
    }

    /// Follows a resized window (otherwise its picture would be squashed).
    func follow(_ window: SCWindow) async {
        guard window.frame.size != self.window?.frame.size, let stream else { return }
        self.window = window
        try? await stream.updateConfiguration(Self.configuration(for: window))
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        queue.async { [self] in
            paused = true
            sharpen?.cancel()
            latest = nil
            encoder = nil
            guard stats.frames > 0 else { return }
            let seconds = max(1, Date().timeIntervalSince(stats.started))
            Log.app.info("view: sent \(self.stats.frames) frames in \(Int(seconds)) s, \(self.stats.bytes / self.stats.frames / 1024) KB each, \(self.video ? "H.264" : "JPEG", privacy: .public)")
            stats.frames = 0
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [self] in
            self.paused = paused
            if !paused { pump() }
        }
    }

    /// Also how the page asks for a fresh start: the next frame stands on its own.
    func setVideo(_ video: Bool) {
        queue.async { [self] in
            self.video = video
            needsKeyframe = true
            latestIsNew = latest != nil
            pump()
        }
    }

    func acknowledge() {
        queue.async { [self] in
            lastAckAt = Date()
            inFlight = max(0, inFlight - 1)
            if !sentAt.isEmpty, pace.acknowledged(after: Date().timeIntervalSince(sentAt.removeFirst())) {
                encoder?.setBitrate(pace.bitrate)
            }
            pump()
        }
    }

    /// An acknowledgement lost on the way mustn't stall the picture for good.
    func recoverIfStalled() {
        queue.async { [self] in
            guard inFlight > 0, Date().timeIntervalSince(lastAckAt) > 4 else { return }
            inFlight = 0
            sentAt = []
            pump()
        }
    }

    /// At most 1280 px wide: plenty for a phone. H.264 needs even sizes.
    private static func configuration(for window: SCWindow) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        let scale = min(2, 1280 / max(window.frame.width, 1))
        configuration.width = Int(window.frame.width * scale) & ~1
        configuration.height = Int(window.frame.height * scale) & ~1
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.queueDepth = 5
        return configuration
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let rawStatus = info[.status] as? Int, SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixels = sampleBuffer.imageBuffer else { return }
        latest = pixels
        latestIsNew = true
        sharpenRounds = 0
        pump()
    }

    private func pump() {
        guard !paused, latestIsNew, let pixels = latest, inFlight < (video ? 10 : 2) else { return }
        if !video, Date().timeIntervalSince(lastSentAt) < 1.0 / 13 {
            // JPEGs are big: hold them to 12 a second.
            queue.asyncAfter(deadline: .now() + 1.0 / 13) { [weak self] in self?.pump() }
            return
        }
        latestIsNew = false
        if video { encodeVideo(pixels) } else { encodeJPEG(pixels) }
    }

    private func deliver(_ frame: Data) {
        lastSentAt = Date()
        sentAt.append(lastSentAt)
        stats.frames += 1
        stats.bytes += frame.count
        send(frame)
    }

    private func encodeVideo(_ pixels: CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        if encoder?.width != width || encoder?.height != height {
            encoder = H264Encoder(width: width, height: height, bitrate: pace.bitrate)
            needsKeyframe = true
        }
        guard let encoder else {
            Log.app.error("view: no H.264 encoder, using JPEG")
            video = false
            return encodeJPEG(pixels)
        }
        if inFlight == 0 { lastAckAt = Date() }
        inFlight += 1
        encoder.encode(pixels, keyframe: needsKeyframe) { [weak self] frame in
            self?.queue.async {
                guard let self else { return }
                if let frame, !self.paused {
                    self.deliver(frame)
                } else {
                    // Never sent, so nothing will acknowledge it, and what follows may build on it.
                    self.inFlight = max(0, self.inFlight - 1)
                    self.needsKeyframe = true
                }
            }
        }
        needsKeyframe = false
        sharpenSoon()
    }

    /// Motion is encoded a little soft. Once the window is still, sending the
    /// same picture again spends the spare bits on crisp text.
    private func sharpenSoon() {
        sharpen?.cancel()
        guard sharpenRounds < 3 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.video, self.latest != nil else { return }
            self.sharpenRounds += 1
            self.latestIsNew = true
            self.pump()
        }
        sharpen = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func encodeJPEG(_ pixels: CVPixelBuffer) {
        let image = CIImage(cvPixelBuffer: pixels)
        // JPEG has no transparency; the rounded corners would come out white.
        let opaque = image.composited(over: CIImage(color: .black).cropped(to: image.extent))
        guard let jpeg = context.jpegRepresentation(
            of: opaque,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.5]
        ) else { return }
        if inFlight == 0 { lastAckAt = Date() }
        inFlight += 1
        deliver(jpeg)
    }
}

/// Picks the video bitrate from how long acknowledgements take: much longer than
/// the best seen means frames are queueing somewhere, so send less; otherwise
/// creep back up.
struct ViewPace {
    static let range = 500_000...6_000_000
    private(set) var bitrate = 3_000_000
    private var best = TimeInterval.infinity
    private var changedAt = Date.distantPast

    /// Returns true when the bitrate changed.
    mutating func acknowledged(after delay: TimeInterval, now: Date = Date()) -> Bool {
        // Let the best drift up slowly, in case the route itself got longer.
        best = min(best * 1.001, delay)
        let queueing = delay > best + 0.12
        guard now.timeIntervalSince(changedAt) > (queueing ? 0.4 : 1) else { return false }
        changedAt = now
        let old = bitrate
        bitrate = min(Self.range.upperBound, max(Self.range.lowerBound, queueing ? bitrate * 7 / 10 : bitrate * 11 / 10))
        return bitrate != old
    }
}

/// The Mac's hardware H.264 encoder, set up for live use: every frame comes out
/// at once and none waits for a later one. Output is a two-byte header ("V",
/// then 1 for a keyframe) and Annex B, which browsers' WebCodecs take as is.
final class H264Encoder: @unchecked Sendable {
    let width: Int
    let height: Int
    private let session: VTCompressionSession
    private let started = Date()

    init?(width: Int, height: Int, bitrate: Int) {
        var session: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        guard VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        ) == noErr, let session else { return nil }
        self.width = width
        self.height = height
        self.session = session
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel),
            (kVTCompressionPropertyKey_ExpectedFrameRate, 30 as CFNumber),
            // Keyframes only when asked for: the connection never loses a frame.
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000 as CFNumber),
        ]
        for (key, value) in properties { VTSessionSetProperty(session, key: key, value: value) }
        setBitrate(bitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func setBitrate(_ bitrate: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
    }

    /// Calls `done` exactly once, with nil if the encoder gave up on the frame.
    func encode(_ pixels: CVPixelBuffer, keyframe: Bool, done: @escaping @Sendable (Data?) -> Void) {
        let time = CMTime(seconds: Date().timeIntervalSince(started), preferredTimescale: 90_000)
        let options = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixels, presentationTimeStamp: time, duration: .invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { status, _, sample in
            done(status == noErr ? sample.flatMap(Self.packet) : nil)
        }
        if status != noErr { done(nil) }
    }

    private static func packet(_ sample: CMSampleBuffer) -> Data? {
        guard let format = sample.formatDescription, let body = try? sample.dataBuffer?.dataBytes() else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let startCode = Data([0, 0, 0, 1])
        var out = Data([0x56, isKeyframe ? 1 : 0])
        if isKeyframe {
            for index in 0..<2 { // SPS, PPS
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                ) == noErr, let pointer else { return nil }
                out += startCode + Data(bytes: pointer, count: size)
            }
        }
        // Each unit comes with a 4-byte length; browsers want start codes instead.
        var offset = body.startIndex
        while offset + 4 <= body.endIndex {
            let length = body[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, offset + 4 + length <= body.endIndex else { return nil }
            out += startCode + body[(offset + 4)..<(offset + 4 + length)]
            offset += 4 + length
        }
        return out
    }
}
