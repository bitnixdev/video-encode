import Foundation

// A command launched through $out/bin is a symlink into the app bundle.
// Foundation does not always identify Bundle.main as that app in this case.
enum EncodeResources {
    static func file(_ name: String) -> URL? {
        let realResources = Bundle.main.executableURL?.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources")
        return [realResources, Bundle.main.resourceURL].compactMap { $0?.appendingPathComponent(name) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

enum EncodeMode: Equatable {
    case xPost
    case quality(crf: Int, preset: String, audioBitrate: Int)
    case sizeTarget(maxBytes: Int64, maxVideoBitrate: Int?, preset: String, audioBitrate: Int)
    case gif(statsMode: String, dither: String)
    case gifski(quality: Int)

    var fileExtension: String {
        switch self {
        case .quality, .sizeTarget, .xPost: return "mp4"
        case .gif, .gifski: return "gif"
        }
    }

    var symbol: String {
        switch self {
        case .quality: return "film"
        case .xPost: return "square.and.arrow.up"
        case .sizeTarget: return "bubble.left.and.bubble.right"
        case .gif, .gifski: return "photo.on.rectangle.angled"
        }
    }
}

struct EncodeProfile: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let height: Int
    let frameRate: Int?
    let mode: EncodeMode

    var fileExtension: String { mode.fileExtension }
    var symbol: String { mode.symbol }
    var byteLimit: Int64? {
        if case .sizeTarget(let maxBytes, _, _, _) = mode { return maxBytes }
        return nil
    }
    var videoBitrateCeiling: Int? {
        if case .sizeTarget(_, let ceiling, _, _) = mode { return ceiling }
        return nil
    }
    var audioBitrate: Int {
        switch mode {
        case .quality(_, _, let rate), .sizeTarget(_, _, _, let rate): return rate
        case .xPost: return 192_000
        case .gif, .gifski: return 0
        }
    }
    var preset: String {
        switch mode {
        case .quality(_, let preset, _), .sizeTarget(_, _, let preset, _): return preset
        case .xPost: return "slow"
        case .gif, .gifski: return ""
        }
    }
    var crf: Int {
        if case .quality(let crf, _, _) = mode { return crf }
        return 23
    }

    init(id: String, title: String, detail: String, height: Int, frameRate: Int? = nil, mode: EncodeMode) {
        self.id = id
        self.title = title
        self.detail = detail
        self.height = height
        self.frameRate = frameRate
        self.mode = mode
    }

    init(id: String, title: String, detail: String, height: Int, byteLimit: Int64?,
         videoBitrateCeiling: Int? = nil, audioBitrate: Int? = nil, frameRate: Int? = nil,
         preset: String? = nil, crf: Int = 23) {
        self.id = id
        self.title = title
        self.detail = detail
        self.height = height
        self.frameRate = frameRate
        if let byteLimit {
            self.mode = .sizeTarget(maxBytes: byteLimit, maxVideoBitrate: videoBitrateCeiling,
                                    preset: preset ?? "slow", audioBitrate: audioBitrate ?? 96_000)
        } else {
            self.mode = .quality(crf: crf, preset: preset ?? "veryslow", audioBitrate: audioBitrate ?? 192_000)
        }
    }
}

enum AudioExportProfile: String, CaseIterable {
    case standard = "Standard"
    case xPost = "X (Twitter)"

    var frameRate: Int { self == .xPost ? 30 : 24 }
    var fileSuffix: String { self == .xPost ? "x-post" : "audio-video" }

    var codecOptions: [String] {
        switch self {
        case .standard: return ["-crf", "20"]
        case .xPost:
            // Target X's upload bitrate without padding static artwork with filler.
            return ["-profile:v", "high", "-b:v", "5M", "-maxrate", "8M", "-bufsize", "10M",
                    "-g", "60", "-x264-params", "open-gop=0", "-profile:a", "aac_low", "-ar", "48000"]
        }
    }
}

enum EncodingProgress {
    static func percent(_ fraction: Double) -> Int {
        guard fraction.isFinite else { return 0 }
        // Keep 100% reserved for completion; finishing MP4 metadata can still
        // take time after ffmpeg has processed the final frame.
        return min(99, Int(min(1, max(0, fraction)) * 100))
    }
}

enum EncodeError: LocalizedError {
    case message(String), cancelled
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .cancelled: return "Encoding cancelled. Originals are unchanged."
        }
    }
}

// One worker per batch. Only cancellation crosses threads; encodes run serially.
final class Encoder {
    private let lock = NSLock()
    private var children: [Process] = []
    private var cancelled = false
    let ffmpeg: URL
    let ffprobe: URL
    let gifski: URL
    private let streamlink: URL

    typealias Recognize = (URL, () throws -> Void) throws -> [SpeechCue]
    private let recognize: Recognize
    private let fileSpeechTool: URL?

    init(fileSpeechTool: URL? = EncodeResources.file("transcribe-file"), recognize: @escaping Recognize = LocalSpeech.recognize) {
        self.fileSpeechTool = fileSpeechTool
        self.recognize = recognize
        func tool(_ name: String) -> URL {
            let bundled = EncodeResources.file(name)
            if let bundled, FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let paths = ["/etc/profiles/per-user/\(NSUserName())/bin", "\(home)/.nix-profile/bin"]
                + (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
            return paths.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
                ?? URL(fileURLWithPath: "/missing/\(name)")
        }
        ffmpeg = tool("ffmpeg")
        ffprobe = tool("ffprobe")
        gifski = tool("gifski")
        streamlink = tool("streamlink")
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        for child in children where child.isRunning { child.terminate() }
    }

    private func checkCancellation() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw EncodeError.cancelled }
    }

    @discardableResult
    private func run(_ executable: URL, _ arguments: [String], work: URL,
                     progress: ((Double) -> Void)? = nil, duration: Double = 1) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = work
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let log = work.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let errors = try FileHandle(forWritingTo: log)
        defer { try? errors.close() }
        process.standardError = errors
        lock.lock()
        if cancelled { lock.unlock(); throw EncodeError.cancelled }
        do {
            try process.run()
            children = [process]
            lock.unlock()
        } catch {
            lock.unlock()
            throw EncodeError.message("Could not start \(executable.lastPathComponent). Reinstall Video Encode with its \(executable.lastPathComponent) dependency.\n\(error.localizedDescription)")
        }
        var data = Data()
        var pending = ""
        while true {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            if let progress {
                pending += String(decoding: chunk, as: UTF8.self)
                while let end = pending.firstIndex(of: "\n") {
                    let line = String(pending[..<end])
                    pending.removeSubrange(...end)
                    if line.hasPrefix("out_time_us="), let time = Double(line.dropFirst(12)) {
                        progress(min(1, max(0, time / 1_000_000 / duration)))
                    }
                }
            } else { data.append(chunk) }
        }
        process.waitUntilExit()
        lock.lock(); children = []; lock.unlock()
        try checkCancellation()
        guard process.terminationStatus == 0 else {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            throw EncodeError.message("\(executable.lastPathComponent) failed: \(text.suffix(3000))")
        }
        return data
    }

    private func runGifskiPipeline(ffmpegArgs: [String], gifskiArgs: [String], work: URL, duration: Double,
                                   progress: (Double) -> Void) throws {
        let stream = Pipe()
        let ffmpegStderr = Pipe()
        let gifskiLog = work.appendingPathComponent("gifski-stderr.log")
        FileManager.default.createFile(atPath: gifskiLog.path, contents: nil)
        let gifskiErrors = try FileHandle(forWritingTo: gifskiLog)
        defer { try? gifskiErrors.close() }

        let ffmpegProcess = Process()
        ffmpegProcess.executableURL = ffmpeg
        ffmpegProcess.arguments = ffmpegArgs
        ffmpegProcess.currentDirectoryURL = work
        ffmpegProcess.standardInput = FileHandle.nullDevice
        ffmpegProcess.standardOutput = stream
        ffmpegProcess.standardError = ffmpegStderr

        let gifskiProcess = Process()
        gifskiProcess.executableURL = gifski
        gifskiProcess.arguments = gifskiArgs
        gifskiProcess.currentDirectoryURL = work
        gifskiProcess.standardInput = stream
        gifskiProcess.standardOutput = FileHandle.nullDevice
        gifskiProcess.standardError = gifskiErrors

        lock.lock()
        if cancelled { lock.unlock(); throw EncodeError.cancelled }
        do {
            try ffmpegProcess.run()
        } catch {
            lock.unlock()
            throw EncodeError.message("Could not start ffmpeg. Reinstall Video Encode with its ffmpeg dependency.\n\(error.localizedDescription)")
        }
        do {
            try gifskiProcess.run()
        } catch {
            ffmpegProcess.terminate()
            lock.unlock()
            try? stream.fileHandleForReading.close()
            try? stream.fileHandleForWriting.close()
            ffmpegProcess.waitUntilExit()
            throw EncodeError.message("Could not start gifski. Reinstall Video Encode with its gifski dependency.\n\(error.localizedDescription)")
        }
        children = [ffmpegProcess, gifskiProcess]
        lock.unlock()

        // Both child processes inherited their pipe ends; close ours so EOF and SIGPIPE propagate cleanly.
        try? stream.fileHandleForReading.close()
        try? stream.fileHandleForWriting.close()
        try? ffmpegStderr.fileHandleForWriting.close()

        let progressPrefixes = ["frame=", "fps=", "stream_", "bitrate=", "total_size=", "out_time", "dup_frames=", "drop_frames=", "speed=", "progress="]
        var pending = ""
        var errorLines: [String] = []
        while true {
            let chunk = ffmpegStderr.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            pending += String(decoding: chunk, as: UTF8.self)
            while let end = pending.firstIndex(of: "\n") {
                let line = String(pending[..<end])
                pending.removeSubrange(...end)
                if line.hasPrefix("out_time_us="), let time = Double(line.dropFirst(12)) {
                    // Reserve the last 5% for gifski flushing its final frames after ffmpeg finishes.
                    progress(min(0.95, max(0, time / 1_000_000 / duration * 0.95)))
                } else if !line.isEmpty && !progressPrefixes.contains(where: { line.hasPrefix($0) }) {
                    errorLines.append(line)
                }
            }
        }
        if !pending.isEmpty && !progressPrefixes.contains(where: { pending.hasPrefix($0) }) {
            errorLines.append(pending)
        }

        ffmpegProcess.waitUntilExit()
        gifskiProcess.waitUntilExit()
        lock.lock(); children = []; lock.unlock()
        try checkCancellation()

        if gifskiProcess.terminationStatus != 0 {
            let gifskiText = (try? String(contentsOf: gifskiLog, encoding: .utf8)) ?? ""
            let ffmpegText = errorLines.joined(separator: "\n")
            let combined = [gifskiText, ffmpegText].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
            throw EncodeError.message("gifski failed: \(combined.suffix(3000))")
        }
        if ffmpegProcess.terminationStatus != 0 {
            let ffmpegText = errorLines.joined(separator: "\n")
            throw EncodeError.message("ffmpeg failed: \(ffmpegText.suffix(3000))")
        }
    }

    func encode(_ input: URL, profile: EncodeProfile, destination: URL,
                progress: @escaping (String, Double) -> Void) throws -> URL {
        try withWorkspace(destination: destination, input: input, suffix: profile.id, fileExtension: profile.fileExtension) { work, output in
            switch profile.mode {
            case .quality, .sizeTarget, .xPost:
                try encodeVideo(input, profile: profile, work: work, output: output, progress: progress)
            case .gif(let statsMode, let dither):
                try encodeGIF(input, profile: profile, statsMode: statsMode, dither: dither, work: work, output: output, progress: progress)
            case .gifski(let quality):
                try encodeGifski(input, profile: profile, quality: quality, work: work, output: output, progress: progress)
            }
        }
    }

    // Freeze complete segments, not Twitch's speculative PREFETCH entries.
    // Only local bytes reach ffmpeg; never give it a remote manifest.
    func snapshot(_ channel: URL) async throws -> HLSVideo {
        let snapshot = try StreamSnapshot()
        let work = snapshot.file.deletingLastPathComponent()
        let output = try run(streamlink, ["--stream-url", channel.absoluteString, "best"], work: work)
        let url = try HLS.source(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        let playlist = try await HLS.lines(url)
        return try freeze(playlist.lines, base: playlist.base, snapshot: snapshot, read: fetchPart)
    }

    func freeze(_ lines: [String], base: URL, snapshot: StreamSnapshot, read: (URL) throws -> Data) throws -> HLSVideo {
        let video = try HLS.media(lines + ["#EXT-X-ENDLIST"], base: base)
        guard let last = video.segments.last, last.initialization == nil else {
            throw EncodeError.message("Expected a transport stream.")
        }
        let work = snapshot.file.deletingLastPathComponent()
        let input = work.appendingPathComponent("live.ts")
        defer { try? FileManager.default.removeItem(at: input) }
        FileManager.default.createFile(atPath: input.path, contents: nil)
        let handle = try FileHandle(forWritingTo: input)
        defer { try? handle.close() }
        // Limit the backup to the latest continuous minute, even for EVENT feeds.
        let recent = video.segments.suffix(30).filter { $0.period == last.period && $0.end > video.duration - 60 }
        for segment in recent {
            try Task.checkCancellation()
            try handle.write(contentsOf: read(segment.url))
        }
        try handle.close()
        try Task.checkCancellation()
        try run(ffmpeg, ["-nostdin", "-v", "error", "-protocol_whitelist", "file", "-f", "mpegts",
                         "-i", input.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy", snapshot.file.path], work: work)
        let result = try run(ffprobe, ["-v", "error", "-show_entries", "format=duration",
                                       "-of", "csv=p=0", snapshot.file.path], work: work)
        guard let duration = Double(String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              duration > 0, duration < 120 else { throw EncodeError.message("Invalid live window.") }
        return HLSVideo(segments: [.init(url: snapshot.file, start: 0, end: duration,
                                         initialization: nil, period: 0, snapshot: snapshot)])
    }

    private func fetchPart(_ url: URL) throws -> Data {
        final class Response: @unchecked Sendable {
            let ready = DispatchSemaphore(value: 0)
            var bytes: Data?
        }
        let response = Response()
        let task = URLSession.shared.dataTask(with: url) { data, reply, error in
            if error == nil, (reply as? HTTPURLResponse)?.statusCode == 200, reply?.url?.scheme == "https" {
                response.bytes = data
            }
            response.ready.signal()
        }
        task.resume()
        defer { task.cancel() }
        while response.ready.wait(timeout: .now() + 0.1) == .timedOut { try checkCancellation() }
        guard let bytes = response.bytes, !bytes.isEmpty else {
            throw EncodeError.message("Could not fetch a segment. Try a fresh HLS URL.")
        }
        return bytes
    }

    // Decode a single, local segment. HLS assets don't normally expose
    // AVAssetImageGenerator frames or AVPlayerItem frame stepping.
    func inspectSegment(_ segment: HLSVideo.Segment, at time: Double?, cache: NSCache<NSURL, NSData>,
                        read: ((URL) throws -> Data)? = nil) throws -> Data {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let local = work.appendingPathComponent("segment")
        fm.createFile(atPath: local.path, contents: nil)
        let handle = try FileHandle(forWritingTo: local)
        defer { try? handle.close() }
        for url in [segment.initialization, segment.url].compactMap({ $0 }) {
            try checkCancellation()
            let key = url as NSURL
            if let bytes = cache.object(forKey: key) {
                try handle.write(contentsOf: bytes as Data)
            } else {
                let bytes = try segment.snapshot.map { try Data(contentsOf: $0.file) } ?? (read ?? fetchPart)(url)
                cache.setObject(bytes as NSData, forKey: key, cost: bytes.count)
                try handle.write(contentsOf: bytes)
            }
        }
        try handle.close()
        let input = ["-v", "error", "-protocol_whitelist", "file", "-f",
                     segment.initialization == nil && segment.snapshot == nil ? "mpegts" : "mov", "-i", local.path]
        guard let time else {
            return try run(ffprobe, input + ["-select_streams", "v:0", "-show_entries", "stream=avg_frame_rate",
                                              "-of", "csv=p=0"], work: work)
        }
        let offset = max(0, min(time, segment.end - 0.1) - segment.start)
        return try run(ffmpeg, input + ["-ss", String(offset), "-frames:v", "1", "-an", "-vf",
                                         "scale=288:162:force_original_aspect_ratio=decrease", "-f", "image2pipe",
                                         "-c:v", "mjpeg", "pipe:1"], work: work)
    }

    struct PreparedClip {
        let clip: HLSClip
        let file: URL
        let cues: [SpeechCue]?
    }

    func prepareClip(_ clip: HLSClip, work: URL,
                     read: ((URL) throws -> Data)? = nil,
                     progress: (String, Double) -> Void) throws -> PreparedClip {
        if let snapshot = clip.snapshot {
            return PreparedClip(clip: clip, file: snapshot.file, cues: nil)
        }
        let local = work.appendingPathComponent(clip.fragmented ? "source.mp4" : "source.ts")
        FileManager.default.createFile(atPath: local.path, contents: nil)
        let handle = try FileHandle(forWritingTo: local)
        defer { try? handle.close() }
        for (index, url) in clip.parts.enumerated() {
            try checkCancellation()
            progress("Fetching segment \(index + 1) of \(clip.parts.count)", Double(index) / Double(clip.parts.count))
            try handle.write(contentsOf: (read ?? fetchPart)(url))
        }
        try handle.close()
        return PreparedClip(clip: clip, file: local, cues: nil)
    }

    func transcribeClip(_ source: PreparedClip, work: URL,
                        progress: (String, Double) -> Void) throws -> PreparedClip {
        if source.cues != nil { return source }
        let clip = source.clip, input = source.file
        let format = clip.formatOptions
        let trim = clip.trimOptions
        guard try probeVideo(input, work: work, formatOptions: format).hasAudio else {
            throw EncodeError.message("This clip has no audio track. Turn off spoken captions or choose another source.")
        }
        progress("Extracting clip audio", 0)
        // Cut before either speech backend sees the audio. The legacy
        // recognizer can now seek its short windows on a clip-local clock.
        let speech = work.appendingPathComponent("clip.caf")
        try run(ffmpeg, ["-nostdin", "-v", "error"] + format + ["-i", input.path] + trim
                + ["-map", "0:a:0", "-af", "aresample=16000:async=1:first_pts=0",
                   "-ac", "1", "-c:a", "pcm_s16le", speech.path], work: work)
        defer { try? FileManager.default.removeItem(at: speech) }
        let cues = try transcribe(input: speech, duration: clip.duration, work: work, progress: progress)
        return PreparedClip(clip: clip, file: input, cues: cues)
    }

    func encodeClip(_ clip: HLSClip, profile: EncodeProfile, destination: URL, captions: CaptionWindow? = nil,
                    read: ((URL) throws -> Data)? = nil,
                    progress: @escaping (String, Double) -> Void) throws -> URL {
        try withWorkspace(destination: destination, input: URL(fileURLWithPath: "Clip"), suffix: profile.id) { work, output in
            var source = try prepareClip(clip, work: work, read: read, progress: progress)
            if captions != nil { source = try transcribeClip(source, work: work, progress: progress) }
            try renderClip(source, profile: profile, work: work, output: output, captions: captions, progress: progress)
        }
    }

    func renderClip(_ source: PreparedClip, profile: EncodeProfile, work: URL, output: URL,
                    captions: CaptionWindow?, progress: @escaping (String, Double) -> Void) throws {
        let clip = source.clip
        if let captions {
            try writeCaptions(source.cues ?? [], duration: clip.duration, work: work, y: 686, captionWindow: captions)
        }
        try encodeVideo(source.file, profile: profile, work: work, output: output, clip: clip,
                        burnCaptions: captions != nil, progress: progress)
        let result = try probeVideo(output, work: work)
        // Allow segment rounding, but never silently accept a large truncation.
        let tolerance = min(clip.duration / 2, min(2, max(0.5, clip.duration * 0.002)))
        guard abs(result.duration - clip.duration) <= tolerance else {
            throw EncodeError.message("The recording did not yield the requested clip duration.")
        }
    }

    private func withWorkspace(destination: URL, input: URL, suffix: String, fileExtension: String = "mp4",
                               body: (URL, URL) throws -> Void) throws -> URL {
        try checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let work = destination.appendingPathComponent(".video-encode-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let output = work.appendingPathComponent("output.\(fileExtension)")
        try body(work, output)
        try checkCancellation()
        let name = String(input.deletingPathExtension().lastPathComponent.prefix(100))
        let result = destination.appendingPathComponent("\(name)-\(suffix)-\(UUID().uuidString.prefix(8)).\(fileExtension)")
        // Same filesystem: publish only a complete file, never overwrite.
        try fm.linkItem(at: output, to: result)
        return result
    }

    func encodeAudio(_ input: URL, card: AudioCard, profile: AudioExportProfile = .standard, destination: URL,
                     progress: @escaping (String, Double) -> Void) throws -> URL {
        try withWorkspace(destination: destination, input: input, suffix: profile.fileSuffix) { work, output in
            progress("Preparing audio card", 0)
            let probe = try run(ffprobe, ["-v", "error", "-select_streams", "a:0", "-show_entries",
                                         "format=duration:stream=codec_type,duration", "-of", "json", input.path], work: work)
            let json = try JSONSerialization.jsonObject(with: probe) as? [String: Any]
            let format = json?["format"] as? [String: Any]
            guard let stream = (json?["streams"] as? [[String: Any]])?.first,
                  let seconds = stream["duration"] as? String ?? format?["duration"] as? String,
                  let duration = Double(seconds), duration.isFinite, duration > 0 else {
                throw EncodeError.message("Choose a file with an audio track and a finite duration.")
            }
            if profile == .xPost && duration < 0.5 {
                throw EncodeError.message("X posts need at least half a second of audio. Choose a longer clip or use Standard.")
            }
            var filter = card.filter(duration: duration, frameRate: profile.frameRate)
            var videoStream = "[video]"
            if card.spokenCaptions {
                let cues = try transcribe(input: input, duration: duration, work: work, progress: progress)
                try writeCaptions(cues, duration: duration, work: work,
                                  y: card.background == nil ? 686 : 392, captionWindow: card.captionWindow)
                filter += ";[video]ass=filename=captions.ass[captioned]"
                videoStream = "[captioned]"
            }
            let poster = work.appendingPathComponent("card.png")
            try card.render(to: poster)
            let args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-i", input.path,
                        "-framerate", String(profile.frameRate), "-i", poster.path, "-filter_complex", filter,
                        "-map", videoStream, "-map", "0:a:0", "-shortest", "-c:v", "libx264", "-preset", "fast",
                        "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k", "-ac", "2"] + profile.codecOptions + [
                        "-map_metadata", "-1", "-map_chapters", "-1", "-movflags", "+faststart", "-progress", "pipe:1", output.path]
            try run(ffmpeg, args, work: work, progress: { progress("Encoding audio video", card.spokenCaptions ? 0.4 + 0.6 * $0 : $0) }, duration: duration)
        }
    }

    private func transcribe(input: URL, duration: Double, work: URL,
                            progress: (String, Double) -> Void) throws -> [SpeechCue] {
        if #available(macOS 26, *), let fileSpeechTool {
            progress("Transcribing the recording on this Mac", 0)
            // AVAudioFile cannot read every ffmpeg input. Supply the same first
            // audio track as the export, on one continuous clock across pauses.
            let pcm = work.appendingPathComponent("speech.caf")
            try run(ffmpeg, ["-nostdin", "-v", "error", "-i", input.path, "-map", "0:a:0",
                             "-af", WordBoundaries.filter, "-c:a", "pcm_s16le", pcm.path], work: work)
            let data = try run(fileSpeechTool, [pcm.path], work: work)
            try FileManager.default.removeItem(at: pcm)
            switch try JSONDecoder().decode(FileSpeechResult.self, from: data) {
            case .transcription(let cues):
                return try WordBoundaries.refine(cues, in: work)
            case .unavailable: break // No supported installed model; use legacy on-device speech.
            }
        }
        // Legacy recognizers have short request limits and may return only
        // the final utterance of a long request. Keep their windows short.
        let wave = work.appendingPathComponent("speech.wav")
        var cues: [SpeechCue] = []
        let window = 12.0
        for start in stride(from: 0.0, to: duration, by: window) {
            progress("Transcribing on this Mac", 0.4 * start / duration)
            try run(ffmpeg, ["-nostdin", "-v", "error", "-y", "-ss", String(start), "-i", input.path,
                             "-t", String(window), "-map", "0:a:0", "-af", WordBoundaries.filter, "-c:a", "pcm_s16le", wave.path], work: work)
            let segments = try WordBoundaries.refine(recognize(wave, checkCancellation), in: work)
            cues += segments.map { SpeechCue(start: start + $0.start, end: start + $0.end, text: $0.text) }
        }
        return cues
    }

    private func writeCaptions(_ cues: [SpeechCue], duration: Double, work: URL, y: Int, captionWindow: CaptionWindow) throws {
        let script = try Captions.script(cues, duration: duration, y: y, window: captionWindow)
        try script.write(to: work.appendingPathComponent("captions.ass"), atomically: false, encoding: .utf8)
    }

    private func probeVideo(_ input: URL, work: URL, formatOptions: [String] = []) throws -> (duration: Double, hasAudio: Bool) {
        let data = try run(ffprobe, ["-v", "error", "-show_entries", "format=duration:stream=codec_type", "-of", "json"] + formatOptions + [input.path], work: work)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let format = json?["format"] as? [String: Any]
        let streams = json?["streams"] as? [[String: Any]] ?? []
        guard streams.contains(where: { $0["codec_type"] as? String == "video" }),
              let durationText = format?["duration"] as? String,
              let duration = Double(durationText), duration.isFinite, duration > 0 else {
            throw EncodeError.message("Cannot read a video duration from \(input.lastPathComponent). Choose a video file with a finite duration.")
        }
        let hasAudio = streams.contains { $0["codec_type"] as? String == "audio" }
        return (duration, hasAudio)
    }

    private func encodeGIF(_ input: URL, profile: EncodeProfile, statsMode: String, dither: String,
                           work: URL, output: URL, progress: @escaping (String, Double) -> Void) throws {
        progress("Inspecting video", 0)
        let info = try probeVideo(input, work: work)
        let fps = profile.frameRate ?? 20
        let scale = "fps=\(fps),scale=w='trunc(min(\(profile.height),ih)*dar/2)*2':h='trunc(min(\(profile.height),ih)/2)*2':flags=lanczos+accurate_rnd,setsar=1"
        let palette = work.appendingPathComponent("palette.png")
        progress("Palette pass", 0)
        try run(ffmpeg, ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", input.path,
                         "-map", "0:v:0", "-vf", "\(scale),palettegen=stats_mode=\(statsMode):reserve_transparent=on",
                         "-frames:v", "1", "-progress", "pipe:1", palette.path],
                work: work, progress: { _ in }, duration: info.duration)
        try checkCancellation()
        progress("Encoding GIF", 0.3)
        try run(ffmpeg, ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                         "-i", input.path, "-i", palette.path,
                         "-filter_complex", "[0:v:0]\(scale)[x];[x][1:v]paletteuse=dither=\(dither):diff_mode=rectangle",
                         "-an", "-map_metadata", "-1", "-map_chapters", "-1", "-loop", "0",
                         "-progress", "pipe:1", output.path],
                work: work, progress: { progress("Encoding GIF", 0.3 + 0.7 * $0) }, duration: info.duration)
    }

    private func encodeGifski(_ input: URL, profile: EncodeProfile, quality: Int,
                              work: URL, output: URL, progress: @escaping (String, Double) -> Void) throws {
        progress("Inspecting video", 0)
        let info = try probeVideo(input, work: work)
        let fps = profile.frameRate ?? 20
        let filter = "fps=\(fps),scale=w='trunc(min(\(profile.height),ih)*dar/2)*2':h='trunc(min(\(profile.height),ih)/2)*2':flags=lanczos+accurate_rnd:out_color_matrix=bt709:out_range=tv,setsar=1,format=yuv444p"
        let ffmpegArgs = ["-nostdin", "-hide_banner", "-loglevel", "error", "-i", input.path,
                          "-map", "0:v:0", "-vf", filter, "-f", "yuv4mpegpipe", "-progress", "pipe:2", "-"]
        let gifskiArgs = ["--fps", String(fps), "--quality", String(quality), "--repeat", "0",
                          "--y4m-color-override", "bt709", "--quiet", "-o", output.path, "-"]
        progress("Encoding GIF", 0)
        try runGifskiPipeline(ffmpegArgs: ffmpegArgs, gifskiArgs: gifskiArgs, work: work, duration: info.duration) {
            progress("Encoding GIF", $0)
        }
    }

    private func encodeVideo(_ input: URL, profile: EncodeProfile, work: URL, output: URL,
                             clip: HLSClip? = nil, burnCaptions: Bool = false,
                             progress: @escaping (String, Double) -> Void) throws {
        progress("Inspecting video", 0)
        let format = clip?.formatOptions ?? []
        let trim = clip?.trimOptions ?? []
        let info = try probeVideo(input, work: work, formatOptions: format)
        let duration = clip?.duration ?? info.duration
        if profile.mode == .xPost && duration < 0.5 {
            throw EncodeError.message("X posts need at least half a second of video.")
        }
        let hasAudio = info.hasAudio
        let audioRate = hasAudio ? profile.audioBitrate : 0
        let maximumRate = profile.videoBitrateCeiling ?? 4_000_000
        var rate = maximumRate
        if let limit = profile.byteLimit {
            let budget = Double(limit) * 8 * 0.94 / duration - Double(audioRate)
            guard budget >= 100_000 else {
                throw EncodeError.message("\(input.lastPathComponent) is too long for \(profile.title) at usable quality. Trim it or choose a larger profile.")
            }
            rate = Int(min(Double(maximumRate), budget))
        }
        // Scale the display aspect ratio (including anamorphic sources), round to
        // even dimensions, and never increase the source's display height.
        // Fit landscape and portrait posts within 1280 × 720 or 720 × 1280.
        let height = profile.mode == .xPost
            ? "min(ih,min(720/min(1,dar),\(profile.height)/max(1,dar)))"
            : "min(\(profile.height),ih)"
        var filter = "scale=w='trunc(\(height)*dar/2)*2':h='trunc(\(height)/2)*2':flags=lanczos,setsar=1"
            + (profile.frameRate.map { ",fps=\($0)" } ?? "")
        if let clip, burnCaptions {
            // Output-side -ss trims AFTER the video filter. Shift only libass
            // to clip time, then restore the same ticks for A/V sync and trim.
            let shift = "round(\(clip.offset)/TB)"
            filter += ",setpts=PTS-\(shift),ass=filename=captions.ass,setpts=PTS+\(shift)"
        }
        let audio = hasAudio ? ["-map", "0:a:0", "-c:a", "aac", "-b:a", String(profile.audioBitrate), "-ac", "2"] : ["-an"]
        for attempt in 1...(profile.byteLimit == nil ? 1 : 2) {
            try checkCancellation()
            let common = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + format + ["-i", input.path] + trim + [
                          "-map", "0:v:0", "-c:v", "libx264", "-profile:v", "high", "-pix_fmt", "yuv420p",
                          "-vf", filter, "-map_metadata", "-1", "-map_chapters", "-1", "-progress", "pipe:1"]
            if profile.byteLimit != nil {
                var settings = ["-preset", profile.preset, "-b:v", String(rate), "-passlogfile", work.appendingPathComponent("pass").path]
                if let ceiling = profile.videoBitrateCeiling {
                    // Bound short-term bursts as well as average file size for
                    // low-bandwidth playback (a two-second decoder buffer).
                    settings += ["-maxrate", String(ceiling), "-bufsize", String(ceiling * 2)]
                }
                let prefix = attempt == 1 ? "" : "Retry · "
                try run(ffmpeg, common + settings + ["-pass", "1", "-an", "-f", "null", "/dev/null"], work: work,
                        progress: { progress(prefix + "Analysis pass", $0 / 2) }, duration: duration)
                try run(ffmpeg, common + settings + ["-pass", "2"] + audio + ["-movflags", "+faststart", output.path], work: work,
                        progress: { progress(prefix + "Encoding pass", 0.5 + $0 / 2) }, duration: duration)
            } else {
                let options = profile.mode == .xPost ? AudioExportProfile.xPost.codecOptions : ["-crf", String(profile.crf)]
                try run(ffmpeg, common + ["-preset", profile.preset] + options + audio + ["-movflags", "+faststart", output.path], work: work,
                        progress: { progress("Encoding", $0) }, duration: duration)
            }
            let size = (try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.int64Value ?? Int64.max
            if let limit = profile.byteLimit, size >= limit {
                rate = Int(Double(rate) * Double(limit) / Double(size) * 0.9)
                if attempt == 2 { throw EncodeError.message("Could not fit the complete video under the upload limit. Trim the video and try again.") }
                continue
            }
            return
        }
        throw EncodeError.message("No output was produced.")
    }
}
