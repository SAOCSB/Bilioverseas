import Foundation

// One run of one offline task, whatever it is made of: asks what to download (`OfflineSourceResolver`), then runs an
// `OfflineDownloadJob` per file — the one MP4, or for DASH the audio file (small, so the total is known early) and
// then the video file — and joins the DASH pair into one MP4. Cancelling keeps every byte written; the next run
// fetches only what is missing.

/// Joins a DASH video file and its audio file (nil: no sound track) into one MP4 at `output`.
typealias OfflineMux = (_ video: URL, _ audio: URL?, _ output: URL) async throws -> Void

struct OfflineRunProgress: Equatable {
    var container: OfflineContainer
    /// The MP4, or the DASH video file.
    var written: OfflineRangeSet
    var total: Int64
    var audioWritten: OfflineRangeSet
    var audioTotal: Int64
    var bytesPerSecond: Double = 0
    /// Both files are complete and are being joined.
    var isMerging = false
}

enum OfflineRunOutcome {
    case completed(OfflineRunProgress)
    case cancelled(OfflineRunProgress)
    case failed(Error, OfflineRunProgress)
}

final class OfflineTaskRun: @unchecked Sendable {
    let taskID: String
    private let layout: OfflineStorageLayout
    private let config: OfflineJobConfig
    private let makeDownloader: () -> BTRDownloading
    private let resolve: () async throws -> OfflineSource
    private let mux: OfflineMux
    private let clock: MonotonicClock
    private let wallClock: () -> Double

    private let lock = NSLock()
    private var state: OfflineRunProgress

    init(task: OfflineTask, layout: OfflineStorageLayout, config: OfflineJobConfig,
         makeDownloader: @escaping () -> BTRDownloading, clock: MonotonicClock = SystemClock.shared,
         wallClock: @escaping () -> Double = { Date().timeIntervalSince1970 },
         resolve: @escaping () async throws -> OfflineSource, mux: @escaping OfflineMux) {
        taskID = task.id
        self.layout = layout
        self.config = config
        self.makeDownloader = makeDownloader
        self.clock = clock
        self.wallClock = wallClock
        self.resolve = resolve
        self.mux = mux
        state = OfflineRunProgress(container: task.container, written: task.written, total: task.totalBytes,
                                   audioWritten: task.audioWritten, audioTotal: task.audioTotalBytes)
    }

    func progress() -> OfflineRunProgress {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    @discardableResult
    private func update(_ change: (inout OfflineRunProgress) -> Void) -> OfflineRunProgress {
        lock.lock()
        defer { lock.unlock() }
        change(&state)
        return state
    }

    /// `onSource` reports what is downloaded (quality, container, representation); `onProgress` fires as bytes
    /// arrive and when the joining starts.
    func run(onSource: @escaping (OfflineSource) -> Void = { _ in },
             onProgress: @escaping (OfflineRunProgress) -> Void = { _ in }) async -> OfflineRunOutcome {
        let source: OfflineSource
        do {
            source = try await resolve()
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || error.btrIsCancellation { return .cancelled(progress()) }
            return .failed(error, progress())
        }
        adopt(source)
        onSource(source)
        let first = OfflineFirstSource(source)

        switch source.container {
        case .progressive:
            let outcome = await download(.video, to: layout.partialURL(for: taskID), first: first, onProgress: onProgress)
            if let stop = outcome { return stop }
            return .completed(progress())
        case .dash:
            if !source.audioURLs.isEmpty {
                let outcome = await download(.audio, to: layout.dashAudioURL(for: taskID), first: first,
                                             onProgress: onProgress)
                if let stop = outcome { return stop }
            }
            let outcome = await download(.video, to: layout.dashVideoURL(for: taskID), first: first, onProgress: onProgress)
            if let stop = outcome { return stop }
            return await merge(hasAudio: !source.audioURLs.isEmpty, onProgress: onProgress)
        }
    }

    /// The bytes on disk only count for the container they were fetched as (another representation of the same
    /// container has another size, which the file's own job notices and starts over from).
    private func adopt(_ source: OfflineSource) {
        update { state in
            guard state.container != source.container else { return }
            state = OfflineRunProgress(container: source.container, written: OfflineRangeSet(), total: 0,
                                       audioWritten: OfflineRangeSet(), audioTotal: 0)
        }
        // Files of the other container are of no use any more, nor is a half-joined MP4.
        let fm = FileManager.default
        switch source.container {
        case .progressive:
            try? fm.removeItem(at: layout.dashVideoURL(for: taskID))
            try? fm.removeItem(at: layout.dashAudioURL(for: taskID))
        case .dash:
            try? fm.removeItem(at: layout.partialURL(for: taskID))
        }
        try? fm.removeItem(at: layout.mergedURL(for: taskID))
    }

    /// Runs the job of one file; nil when the file is complete, else how the run ends.
    private func download(_ kind: MediaKind, to file: URL, first: OfflineFirstSource,
                          onProgress: @escaping (OfflineRunProgress) -> Void) async -> OfflineRunOutcome? {
        if Task.isCancelled { return .cancelled(progress()) }
        let now = progress()
        let resolve = self.resolve
        let job = OfflineDownloadJob(
            taskID: taskID, fileURL: file,
            written: kind == .audio ? now.audioWritten : now.written,
            total: kind == .audio ? now.audioTotal : now.total,
            config: config, downloader: makeDownloader(), clock: clock, wallClock: wallClock,
            resolve: {
                let source: OfflineSource
                if let ready = first.take(kind) {
                    source = ready
                } else {
                    source = try await resolve()
                }
                // One file of the pair, as the single-file job knows a source.
                var one = source
                one.urls = kind == .audio ? source.audioURLs : source.urls
                return one
            })
        let outcome = await job.run(onProgress: { [weak self] p in
            guard let self else { return }
            onProgress(self.store(p, kind: kind))
        })
        switch outcome {
        case .completed(let p):
            onProgress(store(p, kind: kind, speed: 0))
            return nil
        case .cancelled(let p):
            return .cancelled(store(p, kind: kind, speed: 0))
        case .failed(let error, let p):
            return .failed(error, store(p, kind: kind, speed: 0))
        }
    }

    private func store(_ p: OfflineJobProgress, kind: MediaKind, speed: Double? = nil) -> OfflineRunProgress {
        update { state in
            if kind == .audio {
                state.audioWritten = p.written
                state.audioTotal = p.total
            } else {
                state.written = p.written
                state.total = p.total
            }
            state.bytesPerSecond = speed ?? p.bytesPerSecond
        }
    }

    private func merge(hasAudio: Bool, onProgress: (OfflineRunProgress) -> Void) async -> OfflineRunOutcome {
        if Task.isCancelled { return .cancelled(progress()) }
        onProgress(update { $0.isMerging = true })
        let output = layout.mergedURL(for: taskID)
        try? FileManager.default.removeItem(at: output)
        do {
            try await mux(layout.dashVideoURL(for: taskID), hasAudio ? layout.dashAudioURL(for: taskID) : nil, output)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: output)
            let now = update { $0.isMerging = false }
            if Task.isCancelled || error.btrIsCancellation { return .cancelled(now) }
            if error is OfflineDownloadError { return .failed(error, now) }
            let mapped = OfflineFileWriter.mapped(error)
            if mapped == .diskFull { return .failed(mapped, now) }
            return .failed(OfflineDownloadError.mergeFailed((error as NSError).localizedDescription), now)
        }
        return .completed(progress())
    }
}

/// The source the run already resolved, handed once to each file's job (its first question), so a run asks playurl
/// once and not once per file. Later questions (expiring or refused URLs) go to playurl again.
final class OfflineFirstSource: @unchecked Sendable {
    private let lock = NSLock()
    private let source: OfflineSource
    private var taken = Set<MediaKind>()

    init(_ source: OfflineSource) {
        self.source = source
    }

    func take(_ kind: MediaKind) -> OfflineSource? {
        lock.lock()
        defer { lock.unlock() }
        return taken.insert(kind).inserted ? source : nil
    }
}
