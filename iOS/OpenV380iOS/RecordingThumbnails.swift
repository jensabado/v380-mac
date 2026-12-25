import AVFoundation
import CoreImage
import CryptoKit
import SwiftUI
import UIKit
import V380
import VideoToolbox

/// Small, private, on-device previews of SD-card recordings. All store/UI state is
/// main-thread-only; the serial worker owns a separate, cancellable camera session.
/// Browsing is deliberately lower priority than listing, playback and live view.
final class RecordingThumbnailStore: ObservableObject {
    @Published private(set) var revision = 0
    @Published private(set) var unavailable = false

    private struct Request {
        let key: String
        let config: CameraConfig
        let segment: RecordingSegment
    }

    private let memory = NSCache<NSString, UIImage>()
    private let worker = DispatchQueue(label: "openv380.recording-thumbnails", qos: .utility)
    private var pending: [Request] = []
    private var active: ThumbnailJob?
    private var failed = Set<String>()
    private var consecutiveFailures = 0
    private var enabled = false

    init() {
        memory.countLimit = 100
        memory.totalCostLimit = 24 * 1024 * 1024
    }

    static func key(config: CameraConfig?, segment: RecordingSegment) -> String? {
        guard let config else { return nil }
        // Physical camera and complete clip identity, never username or password.
        let identity = "\(config.deviceKey)|\(segment.id)|\(segment.start)|\(segment.end)|\(segment.rawType)|\(segment.fileName ?? "")"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func image(config: CameraConfig?, segment: RecordingSegment) -> UIImage? {
        guard let key = Self.key(config: config, segment: segment) else { return nil }
        return memory.object(forKey: key as NSString)
    }

    /// Safe to call for visible rows while playing: only read cached files then.
    func request(config: CameraConfig?, segment: RecordingSegment, networkAllowed: Bool) {
        guard let config, let key = Self.key(config: config, segment: segment),
              memory.object(forKey: key as NSString) == nil else { return }
        if let url = Self.cacheURL(key), let data = try? Data(contentsOf: url),
           let image = UIImage(data: data) {
            remember(image, for: key)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return
        }
        guard enabled, networkAllowed, consecutiveFailures < 2, !failed.contains(key),
              (active?.key != key || active?.wasCancelled == true), !pending.contains(where: { $0.key == key }) else { return }
        // Latest visible rows take priority. Never download a whole day's previews automatically.
        pending.append(Request(key: key, config: config, segment: segment))
        if pending.count > 8 { pending.removeFirst(pending.count - 8) }
        pump()
    }

    func resume() { enabled = true; pump() }

    /// Cancel the active socket immediately, before a normal playback/listing begins.
    /// Leave it registered until the worker finishes, so there can't be two thumbnail jobs.
    func suspend(resetFailures: Bool = false) {
        enabled = false
        pending.removeAll()
        active?.cancel()
        if resetFailures { failed.removeAll(); consecutiveFailures = 0; unavailable = false }
    }

    /// Deletes only this app's preview cache, never recordings on the SD card.
    func clearCache() {
        suspend(resetFailures: true)
        memory.removeAllObjects()
        revision &+= 1
        worker.async {
            if let directory = Self.cacheDirectory { try? FileManager.default.removeItem(at: directory) }
        }
    }

    private func remember(_ image: UIImage, for key: String) {
        let w = image.cgImage?.width ?? 320, h = image.cgImage?.height ?? 180
        memory.setObject(image, forKey: key as NSString, cost: w * h * 4)
        revision &+= 1
    }

    private func pump() {
        guard enabled, consecutiveFailures < 2, active == nil, !pending.isEmpty else { return }
        let request = pending.removeFirst()
        guard memory.object(forKey: request.key as NSString) == nil else { pump(); return }
        let job = ThumbnailJob(key: request.key, config: request.config, segment: request.segment)
        active = job
        worker.async { [weak self] in
            let jpeg = job.run()
            if let jpeg, !job.wasCancelled { Self.save(jpeg, key: request.key) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active === job else { return }
                self.active = nil
                if !job.wasCancelled {
                    if let jpeg, let image = UIImage(data: jpeg) {
                        self.consecutiveFailures = 0
                        self.remember(image, for: request.key)
                    } else {
                        self.failed.insert(request.key)
                        self.consecutiveFailures += 1
                        // Some firmware has limited or unsupported playback sessions.
                        // After two consecutive misses, stop until the user refreshes the list.
                        if self.consecutiveFailures >= 2 { self.pending.removeAll(); self.unavailable = true }
                    }
                }
                // Give the camera a brief breather between jobs.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.pump() }
            }
        }
    }

    private static var cacheDirectory: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("com.openv380.mac", isDirectory: true)
            .appendingPathComponent("recording-thumbnails-v1", isDirectory: true)
    }

    private static func cacheURL(_ key: String) -> URL? {
        cacheDirectory?.appendingPathComponent(key + ".jpg")
    }

    private static func save(_ jpeg: Data, key: String) {
        guard let directory = cacheDirectory, let url = cacheURL(key) else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            // Not in Photos, not in iCloud, and unavailable while the phone is locked.
            try jpeg.write(to: url, options: [.atomic, .completeFileProtection])
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
            let all = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            let sorted = all.filter { $0.pathExtension == "jpg" }.sorted {
                let a = (try? $0.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                return a > b
            }
            var bytes = 0
            for (index, file) in sorted.enumerated() {
                bytes += (try? file.resourceValues(forKeys: keys).fileSize) ?? 0
                if index >= 160 || bytes > 12 * 1024 * 1024 { try? fm.removeItem(at: file) }
            }
        } catch { Diag.log("rec thumbnail cache unavailable") }
    }
}

/// Fetch at most one preview image from an actual recording. No changes to the
/// camera's settings and no full recording is downloaded or stored.
private final class ThumbnailJob {
    let key: String
    private let segment: RecordingSegment
    private let session: CameraSession
    private let mutex = NSLock()
    private var cancelled = false
    private var expired = false

    init(key: String, config: CameraConfig, segment: RecordingSegment) {
        self.key = key
        self.segment = segment
        self.session = makeCameraSession(config, recording: segment)
    }

    var wasCancelled: Bool { mutex.lock(); defer { mutex.unlock() }; return cancelled }
    private var shouldStop: Bool { mutex.lock(); defer { mutex.unlock() }; return cancelled || expired }

    func cancel() {
        mutex.lock(); cancelled = true; mutex.unlock()
        session.cancel()
    }

    private func expire() {
        mutex.lock(); expired = true; mutex.unlock()
        session.cancel()
    }

    func run() -> Data? {
        let deadline = DispatchWorkItem { [weak self] in self?.expire() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: deadline)
        defer {
            deadline.cancel()
            session.stopPlayback()
            session.close()
        }
        let decoder = ThumbnailDecoder()
        var result: Data?
        var count = 0
        do {
            try session.authenticateAnywhere(shouldStop: { self.shouldStop })
            guard !shouldStop else { return nil }
            _ = try session.startPlayback(segment, from: segment.start)
            try session.receivePlayback { frame in
                guard !self.shouldStop, result == nil else { return }
                guard frame.kind == .video else { return }
                count += 1
                result = decoder.imageData(frame)
                if result != nil || count >= 60 { self.session.cancel() }
            }
        } catch {
            // We intentionally stop the socket after the first image.
            if result == nil, !wasCancelled { Diag.log("rec thumbnail unavailable: \(error)") }
        }
        return wasCancelled ? nil : result
    }
}

/// Decode the first decodable frame to a thumbnail using the same complete
/// H.264/H.265 format handling as playback, but without touching its display layer.
private final class ThumbnailDecoder {
    private let converter = AnnexBConverter(recordingPlayback: true)
    private var decoder: VTDecompressionSession?
    private var activeFormat: CMVideoFormatDescription?
    private let context = CIContext()
    private var firstTimestamp: UInt64?

    deinit { if let decoder { VTDecompressionSessionInvalidate(decoder) } }

    func imageData(_ frame: MediaFrame) -> Data? {
        // Use relative timestamps so reordered frames still have sensible timing.
        if firstTimestamp == nil { firstTimestamp = frame.timestamp }
        let offset = frame.timestamp >= firstTimestamp! ? frame.timestamp - firstTimestamp! : 0
        let pts = CMTime(value: Int64(clamping: offset), timescale: 1000)
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        guard let sample = converter.sampleBuffer(from: frame.payload, isKeyFrame: frame.isKeyFrame, timing: timing),
              let format = converter.formatDescription else { return nil }

        if decoder == nil || activeFormat !== format {
            if let decoder { VTDecompressionSessionInvalidate(decoder) }
            decoder = nil
            let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            var newDecoder: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                       formatDescription: format, decoderSpecification: nil,
                                                       imageBufferAttributes: attributes as CFDictionary,
                                                       outputCallback: nil, decompressionSessionOut: &newDecoder)
            guard status == noErr, let newDecoder else { return nil }
            decoder = newDecoder
            activeFormat = format
        }
        guard let decoder else { return nil }
        // Without asynchronous/temporal flags the callback completes before the
        // function returns. Finish pending frames as an extra precaution.
        let output = ThumbnailPixelBuffer()
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, imageBuffer, _, _ in
            if status == noErr { output.store(imageBuffer) }
        }
        guard status == noErr else { return nil }
        VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        guard let buffer = output.image else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        let longest = max(image.extent.width, image.extent.height)
        guard longest > 0 else { return nil }
        let scale = min(1, 320 / longest)
        let resized = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(resized, from: resized.extent.integral) else { return nil }
        // Aspect fit, not crop: both lenses are preserved in a composite recording.
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.72)
    }
}

private final class ThumbnailPixelBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CVImageBuffer?
    func store(_ buffer: CVImageBuffer?) {
        lock.lock(); value = buffer; lock.unlock()
    }
    var image: CVImageBuffer? {
        lock.lock(); defer { lock.unlock() }; return value
    }
}
