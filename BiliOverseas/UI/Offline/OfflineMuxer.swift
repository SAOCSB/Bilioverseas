import AVFoundation
import Foundation

/// 离线缓存 above 1080P and for 番剧 arrives as two DASH files, video and audio. This joins them into the one MP4 the
/// player opens (`PlaybackItem.localFileURL`), without re-encoding: the samples are copied as they are.
enum OfflineMuxer {
    /// `OfflineDownloadManager.Dependencies.mux`.
    static func mux(video: URL, audio: URL?, output: URL) async throws {
        let composition = AVMutableComposition()
        let options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]

        let videoAsset = AVURLAsset(url: video, options: options)
        guard let picture = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw OfflineDownloadError.mergeFailed("没有视频轨道")
        }
        let pictureRange = try await picture.load(.timeRange)
        guard let pictureTrack = composition.addMutableTrack(withMediaType: .video,
                                                             preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw OfflineDownloadError.mergeFailed("无法建立视频轨道")
        }
        try pictureTrack.insertTimeRange(pictureRange, of: picture, at: .zero)
        pictureTrack.preferredTransform = try await picture.load(.preferredTransform)

        if let audio {
            let audioAsset = AVURLAsset(url: audio, options: options)
            guard let sound = try await audioAsset.loadTracks(withMediaType: .audio).first else {
                throw OfflineDownloadError.mergeFailed("没有音频轨道")
            }
            let soundRange = try await sound.load(.timeRange)
            guard let soundTrack = composition.addMutableTrack(withMediaType: .audio,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw OfflineDownloadError.mergeFailed("无法建立音频轨道")
            }
            try soundTrack.insertTimeRange(soundRange, of: sound, at: .zero)
        }
        try Task.checkCancellation()

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw OfflineDownloadError.mergeFailed("无法导出")
        }
        try? FileManager.default.removeItem(at: output)
        session.outputURL = output
        session.outputFileType = .mp4
        let export = ExportBox(session)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                export.session.exportAsynchronously { continuation.resume() }
            }
        } onCancel: {
            export.session.cancelExport()
        }
        switch session.status {
        case .completed:
            return
        case .cancelled:
            throw CancellationError()
        default:
            throw session.error ?? OfflineDownloadError.mergeFailed("导出失败")
        }
    }

    /// `OfflineDownloadManager.Dependencies.inspect`: the length and the shape (as shown) of a finished file.
    static func inspect(_ url: URL) async -> OfflineMediaFacts? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        var facts = OfflineMediaFacts()
        if duration.isNumeric, duration.seconds.isFinite { facts.duration = max(0, duration.seconds) }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let shown = CGRect(origin: .zero, size: size).applying(transform)
            facts.width = Int(abs(shown.width).rounded())
            facts.height = Int(abs(shown.height).rounded())
        }
        return facts
    }

    /// The export session crosses into the cancellation handler (it is safe to cancel from any thread).
    private final class ExportBox: @unchecked Sendable {
        let session: AVAssetExportSession

        init(_ session: AVAssetExportSession) {
            self.session = session
        }
    }
}
