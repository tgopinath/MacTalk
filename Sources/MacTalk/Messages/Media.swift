import AppKit
import AVFoundation
import CoreLocation
import Foundation
import MacTalkCore
import Observation
@preconcurrency import Speech

/// Records one voice message at a time: AAC, mono, 32 kbps (about 240 KB a minute).
@MainActor
final class VoiceRecorder {
    private var recorder: AVAudioRecorder?
    private var url: URL?

    var isRecording: Bool { recorder?.isRecording ?? false }

    func start() throws {
        cancel()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mactalk-voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 22_050,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        guard recorder.record(forDuration: MediaLimits.maxVoiceSeconds + 1) else { throw MacTalkError.microphoneDenied }
        self.recorder = recorder
        self.url = url
    }

    /// Stops and returns the file, or nil if nothing was recorded.
    func stop() -> URL? {
        guard let recorder, let url else { return nil }
        recorder.stop()
        self.recorder = nil
        self.url = nil
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return size > 0 ? url : nil
    }

    func cancel() {
        recorder?.stop()
        recorder?.deleteRecording()
        recorder = nil
        url = nil
    }
}

/// Plays voice messages one after another, so a burst of channel messages sounds like a walkie-talkie.
@MainActor @Observable
final class VoicePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var playing: MessageID?
    private var player: AVAudioPlayer?
    private var queue: [(MessageID, URL)] = []
    var volume: Float = 1

    func play(_ id: MessageID, url: URL) {
        queue.removeAll()
        start(id, url)
    }

    /// Adds to the end of the queue (auto-play of incoming messages).
    func enqueue(_ id: MessageID, url: URL) {
        guard playing != id, !queue.contains(where: { $0.0 == id }) else { return }
        if playing == nil { start(id, url) } else { queue.append((id, url)) }
    }

    func stop() {
        queue.removeAll()
        player?.stop()
        player = nil
        playing = nil
    }

    private func start(_ id: MessageID, _ url: URL) {
        player?.stop()
        guard let p = try? AVAudioPlayer(contentsOf: url) else { playing = nil; next(); return }
        p.delegate = self
        p.volume = volume
        p.play()
        player = p
        playing = id
    }

    private func next() {
        guard !queue.isEmpty else { return }
        let (id, url) = queue.removeFirst()
        start(id, url)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.player = nil
            self.playing = nil
            self.next()
        }
    }
}

/// On-device speech-to-text for voice messages. Audio never leaves the Mac for this.
enum Transcriber {
    enum Availability { case ready, notAsked, denied, unsupported }

    static var availability: Availability {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            guard let r = SFSpeechRecognizer(), r.supportsOnDeviceRecognition else { return .unsupported }
            return .ready
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    static func requestAccess() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in cont.resume() }
            }
        }
        return availability == .ready
    }

    static func transcribe(_ url: URL) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition else {
            throw MacTalkError.server("Voice-to-text isn't available for your language on this Mac.")
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let box = TaskBox()
        return try await withCheckedThrowingContinuation { cont in
            box.task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    box.finish { cont.resume(returning: result.bestTranscription.formattedString) }
                } else if let error {
                    box.finish { cont.resume(throwing: error) }
                }
            }
        }
    }

    /// Makes sure the continuation resumes exactly once.
    private final class TaskBox: @unchecked Sendable {
        var task: SFSpeechRecognitionTask?
        private var done = false
        private let lock = NSLock()
        func finish(_ work: () -> Void) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            done = true
            work()
        }
    }
}

/// One-off location fix for "Share Location". Asks for permission the first time.
@MainActor
final class LocationFetcher: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var waiting: [CheckedContinuation<CLLocation, Error>] = []
    private var authWaiting: [CheckedContinuation<Void, Never>] = []

    enum Accuracy { case approximate, best }

    init(accuracy: Accuracy = .approximate) {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = accuracy == .best ? kCLLocationAccuracyBest : kCLLocationAccuracyHundredMeters
    }

    func current() async throws -> CLLocation {
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { cont in
                authWaiting.append(cont)
                manager.requestWhenInUseAuthorization()
            }
        }
        switch manager.authorizationStatus {
        case .authorized, .authorizedAlways: break
        default:
            throw MacTalkError.server("MacTalk can't see your location. Turn it on in System Settings › Privacy & Security › Location Services.")
        }
        return try await withCheckedThrowingContinuation { cont in
            waiting.append(cont)
            if waiting.count == 1 { manager.requestLocation() }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.manager.authorizationStatus != .notDetermined else { return }
            let list = self.authWaiting
            self.authWaiting.removeAll()
            list.forEach { $0.resume() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        Task { @MainActor in
            let list = self.waiting
            self.waiting.removeAll()
            list.forEach { $0.resume(returning: location) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            let list = self.waiting
            self.waiting.removeAll()
            list.forEach { $0.resume(throwing: MacTalkError.server("Couldn't find your location. Try again in a moment.")) }
        }
    }
}

/// Shrinks a picture to at most 1280 px and re-encodes it as JPEG small enough for the database.
enum PhotoEncoder {
    static func jpeg(from url: URL) throws -> Data {
        guard let image = NSImage(contentsOf: url),
              let rep = image.representations.first else { throw MacTalkError.server("That file isn't a picture MacTalk can read.") }
        let pixelsWide = rep.pixelsWide > 0 ? Double(rep.pixelsWide) : Double(image.size.width)
        let pixelsHigh = rep.pixelsHigh > 0 ? Double(rep.pixelsHigh) : Double(image.size.height)
        var side = MediaLimits.maxPhotoSide
        while side >= 320 {
            let size = MediaLimits.fit(width: pixelsWide, height: pixelsHigh, maxSide: side)
            for quality in [0.8, 0.65, 0.5] {
                if let data = encode(image, width: size.width, height: size.height, quality: quality),
                   data.count <= MediaLimits.maxBlobBytes {
                    return data
                }
            }
            side *= 0.75
        }
        throw MacTalkError.server("That picture is too large to send.")
    }

    private static func encode(_ image: NSImage, width: Int, height: Int, quality: Double) -> Data? {
        guard width > 0, height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        bitmap.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
