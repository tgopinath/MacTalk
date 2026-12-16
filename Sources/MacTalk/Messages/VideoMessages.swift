@preconcurrency import AVFoundation
import AVKit
import AppKit
import Foundation
import MacTalkCore
import SwiftUI

/// Turns any movie file into a small MP4 (H.264/AAC, at most 640x480 and 15 s) that fits one
/// database blob. Longer clips are cut at 15 s; if the result is still too big, a lower preset is tried.
enum VideoEncoder {
    struct Clip: Sendable { let url: URL; let duration: TimeInterval }

    static func mp4(from source: URL) async throws -> Clip {
        let asset = AVURLAsset(url: source)
        guard (try? await asset.loadTracks(withMediaType: .video).isEmpty) == false else {
            throw MacTalkError.server("That file isn't a video MacTalk can read.")
        }
        let length = (try? await asset.load(.duration).seconds) ?? MediaLimits.maxVideoSeconds
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: min(length, MediaLimits.maxVideoSeconds), preferredTimescale: 600))
        for preset in [AVAssetExportPreset640x480, AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality] {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("mactalk-video-\(UUID().uuidString).mp4")
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            session.outputURL = out
            session.outputFileType = .mp4
            session.timeRange = range
            session.shouldOptimizeForNetworkUse = true
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { cont.resume() }
            }
            guard session.status == .completed else { try? FileManager.default.removeItem(at: out); continue }
            let size = (try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
            if size <= MediaLimits.maxBlobBytes {
                let duration = (try? await AVURLAsset(url: out).load(.duration).seconds) ?? range.duration.seconds
                return Clip(url: out, duration: min(duration, MediaLimits.maxVideoSeconds))
            }
            try? FileManager.default.removeItem(at: out)
        }
        throw MacTalkError.server("That video is too large to send, even shrunk. Try a shorter clip.")
    }
}

/// Inline player for a video message. WebM clips (from some Android browsers) can't play in
/// AVFoundation, so those open in your default browser instead.
struct VideoContent: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let threadID: ThreadID
    @State private var url: URL?
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
                    .frame(width: 260, height: 195)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else if let url, url.pathExtension == "webm" {
                Button { NSWorkspace.shared.open(url) } label: {
                    Label("Video (\(CallDurationFormatter.string(message.duration ?? 0))) · Open", systemImage: "play.rectangle")
                }
                .help("This clip was recorded in WebM, which macOS can't play here. It opens in your browser.")
            } else if failed {
                Label("Video unavailable", systemImage: "video.slash").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).frame(width: 160, height: 100)
            }
        }
        .task {
            url = await model.messages?.mediaURL(for: message, in: threadID)
            failed = url == nil
            if let url, url.pathExtension == "mp4" { player = AVPlayer(url: url) }
        }
        .onDisappear { player?.pause() }
    }
}
