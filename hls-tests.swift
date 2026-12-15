import AVFoundation
import Foundation

@main
struct ClipTests {
    static func main() throws {
        for (link, expected) in [
            ("https://www.twitch.tv/videos/123456789/", "twitch/123456789"),
            ("https://youtu.be/ab-Def_12Q4/", "youtube/ab-Def_12Q4"),
            ("https://www.twitch.tv/videos/123456789?t=3h&token=private", "twitch/123456789"),
            ("https://www.youtube.com/watch?list=private&v=ab-Def_12Q4", "youtube/ab-Def_12Q4"),
            ("https://youtu.be/ab-Def_12Q4?si=private", "youtube/ab-Def_12Q4"),
            ("https://www.youtube.com/live/ab-Def_12Q4", "youtube/ab-Def_12Q4")
        ] {
            let lookup = try VODResolver.request(for: HLS.source(link))
            precondition(lookup?.absoluteString == "https://a7sovyxb55dc4kkbojls7yxgby0fvvci.lambda-url.us-west-2.on.aws/\(expected)")
        }
        for (link, seconds) in [
            ("https://www.twitch.tv/videos/2958753926?t=6h49m20s", 24560.0),
            ("https://www.youtube.com/watch?v=ab-Def_12Q4&t=24560", 24560),
            ("https://youtu.be/ab-Def_12Q4?si=share&t=90s", 90),
            ("https://www.youtube.com/embed/ab-Def_12Q4?start=72", 72),
            ("https://youtu.be/ab-Def_12Q4#t=1m2.5s", 62.5),
            ("https://youtu.be/ab-Def_12Q4#share&t=2m10s&x=1", 130),
            ("https://www.twitch.tv/videos/2958753926?t=1h5s", 3605)
        ] {
            let url = try HLS.source(link)
            precondition(VODResolver.timestamp(in: url) == seconds)
            let request = try VODResolver.request(for: url)
            precondition(request != nil && request?.query == nil && request?.fragment == nil)
        }
        for invalid in ["", "NaN", "-1", "1h2h", "2m30sX", "10s2m", "1e99", "5h-1m"] {
            let url = try HLS.source("https://www.twitch.tv/videos/2958753926?t=" + invalid)
            precondition(VODResolver.timestamp(in: url) == nil)
        }
        for path in ["www.twitch.tv/videos/not-an-id", "www.youtube.com/watch?v=bad%2Fpart123", "youtu.be/short"] {
            do {
                _ = try VODResolver.request(for: HLS.source("https://" + path))
                preconditionFailure("Invalid ID accepted")
            } catch EncodeError.message {}
        }
        let info = Data(#"""
        {"formats":[
          {"protocol":"https","url":"https://cdn.example/file.mp4"},
          {"protocol":"m3u8","url":"https://cdn.example/silent","acodec":"none"},
          {"protocol":"m3u8","url":"https://cdn.example/audio","vcodec":"none"},
          {"protocol":"m3u8","url":"https://cdn.example/low","height":360,"tbr":500.25},
          {"protocol":"m3u8_native","url":"https://cdn.example/high?sig=a%2Fb","height":1080,"fps":59.94},
          {"protocol":"m3u8","url":"https://cdn.example/low","height":360}
        ]}
        """#.utf8)
        let streams = try VODResolver.variants(from: info)
        precondition(streams.map(\.url.absoluteString) == ["https://cdn.example/high?sig=a%2Fb", "https://cdn.example/low"])
        let resolvedMaster = try HLS.variants(["#EXT-X-STREAM-INF:BANDWIDTH=500000", "rendition.m3u8"],
                                              base: streams[0].url)
        precondition(resolvedMaster.first?.url.absoluteString == "https://cdn.example/rendition.m3u8")
        for unavailable in [#"{"is_live":true}"#, #"{"formats":[]}"#, #"{"error":"private"}"#] {
            precondition((try? VODResolver.variants(from: Data(unavailable.utf8))) == nil)
        }
        let base = try HLS.source("https://video.example/vod/media.m3u8?token=signed")
        let launch = ["video-encode", "--clip-stream", "twitch", "zackrawrr"]
        precondition(StreamSource(launch)?.channel.absoluteString == "https://www.twitch.tv/zackrawrr")
        precondition(StreamSource(launch + ["unexpected"]) == nil)
        precondition(StreamSource(["ve", "--clip-stream", "kick", "some-channel"])?.channel.host == "kick.com")
        precondition(StreamSource(["ve", "--clip-stream", "other", "user"]) == nil)
        precondition(StreamSource(["ve", "--clip-stream", "twitch", "user/videos"]) == nil)
        let liveInfo = Data(#"{"is_live":true,"formats":[{"protocol":"m3u8","url":"https://video.example/archive"}]}"#.utf8)
        precondition((try? VODResolver.variants(from: liveInfo)) == nil)
        let archiveChoices = try VODResolver.variants(from: liveInfo, twitchArchive: true)
        precondition(archiveChoices.first?.url.lastPathComponent == "archive")
        let event = ["#EXTM3U", "#EXT-X-PLAYLIST-TYPE:EVENT", "#EXT-X-MEDIA-SEQUENCE:0",
                     "#EXTINF:10,", "0.ts", "#EXTINF:10,", "1.ts"]
        let archive = try HLS.media(event, base: base, twitchArchive: true)
        precondition(archive.duration == 20 && archive.segments.last?.url.lastPathComponent == "1.ts")
        precondition((try? HLS.media(event, base: base)) == nil)
        for missing in [1, 2] {
            var rolling = event
            rolling.remove(at: missing)
            precondition((try? HLS.media(rolling, base: base, twitchArchive: true)) == nil)
        }
        let direct = try VODResolver.request(for: base)
        precondition(direct == nil)
        let choices = try HLS.variants([
            "#EXT-X-STREAM-INF:BANDWIDTH=1000000,CODECS=\"avc1,mp4a\",RESOLUTION=640x360", "low.m3u8",
            "#EXT-X-STREAM-INF:BANDWIDTH=4000000", "../high.m3u8?sig=a%2Fb"
        ], base: base)
        precondition(choices.first?.url.absoluteString == "https://video.example/high.m3u8?sig=a%2Fb")
        precondition(choices.last!.label.contains("640x360"))
        let day = try HLS.media((0..<14400).flatMap { ["#EXTINF:6,", "\($0).ts"] } + ["#EXT-X-ENDLIST"], base: base)
        precondition(day.initialSelection(at: 24560) == 24560...24590)
        precondition(day.initialSelection(at: 86395) == 86395...86400)
        precondition(day.initialSelection(at: 86400) == 0...30)
        precondition(day.initialSelection(at: 100000) == 0...30)
        for index in Array(stride(from: 0, to: 14400, by: 137)) + [14399] {
            let start = Double(index * 6)
            let clip = try day.clip(from: start + 0.25, to: start + 6)
            precondition(clip.parts.map(\.lastPathComponent) == ["\(index).ts"] && clip.offset == 0.25)
        }
        for tag in ["#EXT-X-BYTERANGE:100", "#EXT-X-KEY:METHOD=AES-128", "#EXT-X-GAP"] {
            precondition((try? HLS.media([tag, "#EXTINF:1,", "a.ts", "#EXT-X-ENDLIST"], base: base)) == nil)
        }
        let separate = ["#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",URI=\"audio.m3u8\"",
                        "#EXT-X-STREAM-INF:BANDWIDTH=800000,AUDIO=\"a\"", "silent.m3u8"]
        precondition((try? HLS.variants(separate, base: base)) == nil)
        let mixed = try HLS.variants(separate + ["#EXT-X-STREAM-INF:BANDWIDTH=500000", "muxed.m3u8"], base: base)
        precondition(mixed.map(\.url.lastPathComponent) == ["muxed.m3u8"])
        for boundary in ["#EXT-X-DISCONTINUITY", "#EXT-X-MAP:URI=\"new.mp4\""] {
            let media = try HLS.media(["#EXTINF:3,", "a.ts", boundary, "#EXTINF:2,", "b.ts", "#EXT-X-ENDLIST"], base: base)
            precondition((try? media.clip(from: 2, to: 4)) == nil)
            precondition((try? media.clip(from: 3, to: 5)) != nil)
        }
        let settings = ClipSettings(version: 1, address: "https://www.twitch.tv/videos/2958753926",
                                    quality: "format:1080p60", start: 12059.341, end: 12075.938,
                                    cursor: 12075.938, zoom: 60, jump: "03:20:00", profileID: "discord-classic",
                                    spokenCaptions: true, captionWindow: .ms125)
        let parent = HLSVariant(url: base, label: "1080p", bandwidth: 1000, formatID: "parent")
        let child = HLSVariant(url: base, label: "1080p", bandwidth: 2000, formatID: "1080p60")
        var nested = settings
        nested.parentQuality = parent.qualityKey
        let root = try nested.select([child, parent], resolver: true)
        let leaf = try nested.select([parent, child])
        precondition(root == parent && leaf == child)
        precondition((try? nested.select([child, child])) == nil && (try? nested.select([parent])) == nil)
        let text = try settings.encoded()
        let restored = try ClipSettings.decode(text, profiles: ["discord-classic"])
        precondition(restored == settings)
        precondition((try? ClipSettings.decode(text, profiles: ["720p"])) == nil)
        for invalid in ["not settings", text.replacingOccurrences(of: "12059.341", with: "13000"),
                        text.replacingOccurrences(of: "https://", with: "file://")] {
            precondition((try? ClipSettings.decode(invalid, profiles: ["discord-classic"])) == nil)
        }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let lines = try String(contentsOf: folder.appendingPathComponent("media.m3u8"), encoding: .utf8)
            .components(separatedBy: .newlines)
        let media = try HLS.media(lines, base: base)
        let clip = try media.clip(from: 4.25, to: 6.75)
        let segment = media.segment(at: 4)!
        precondition(segment.start == 4 && media.segment(at: media.duration)?.end == media.duration)
        let cache = NSCache<NSURL, NSData>()
        var fetched = [String]()
        func load(_ url: URL) throws -> Data {
            fetched.append(url.lastPathComponent)
            return try Data(contentsOf: folder.appendingPathComponent(url.lastPathComponent))
        }
        let abandoned = Encoder()
        do {
            _ = try abandoned.inspectSegment(segment, at: 4.5, cache: NSCache()) { url in
                abandoned.cancel()
                return try Data(contentsOf: folder.appendingPathComponent(url.lastPathComponent))
            }
            preconditionFailure("Cancelled hover returned an image")
        } catch EncodeError.cancelled {}
        let probe = Encoder()
        let image = try probe.inspectSegment(segment, at: 4.5, cache: cache, read: load)
        precondition(image.starts(with: [0xff, 0xd8]) && image.count > 1000)
        let fps = try probe.inspectSegment(segment, at: nil, cache: cache, read: load)
        precondition(String(decoding: fps, as: UTF8.self).hasPrefix("30/1"))
        precondition(fetched == (clip.fragmented ? ["init.mp4", "media2.m4s"] : ["media2.ts"]))
        let profile = EncodeProfile(id: "clip", title: "Clip", detail: "", height: 180, byteLimit: nil, preset: "fast")
        if !clip.fragmented {
            func queuedSnapshot() throws -> HLSClip {
                let live = ["#EXTINF:2,", "previous-period.ts", "#EXT-X-DISCONTINUITY"]
                    + lines.filter { $0 != "#EXT-X-ENDLIST" } + ["#EXT-X-TWITCH-PREFETCH:missing.ts"]
                let recording = try probe.freeze(live, base: base, snapshot: StreamSnapshot(), read: load)
                precondition(abs(recording.duration - 8) < 0.1)
                return try recording.clip(from: 4.25, to: 6.75)
            }
            let queued = try queuedSnapshot()
            // Original session gone; preview/export must not refetch expired URLs.
            let prepared = try probe.prepareClip(queued, work: folder, read: { _ in
                preconditionFailure("Refetched live media")
            }) { _, _ in }
            precondition(FileManager.default.fileExists(atPath: prepared.file.path))
            precondition(queued.offset == 4.25 && queued.duration == 2.5)
        }
        let cancelled = Encoder()
        var reads = 0
        do {
            _ = try cancelled.encodeClip(clip, profile: profile, destination: folder, read: { _ in
                reads += 1
                cancelled.cancel()
                return Data([0])
            }) { _, _ in }
            preconditionFailure("Cancelled clip was published")
        } catch EncodeError.cancelled {}
        let remaining = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(reads == 1 && !remaining.contains(where: { $0.hasPrefix(".video-encode-") }))
        var requested = [String]()
        let output = try Encoder().encodeClip(clip, profile: profile, destination: folder, read: { url in
            requested.append(url.lastPathComponent)
            return try Data(contentsOf: folder.appendingPathComponent(url.lastPathComponent))
        }) { _, _ in }
        precondition(requested == (clip.fragmented ? ["init.mp4", "media2.m4s", "media3.m4s"] : ["media2.ts", "media3.ts"]))
        // A 1.25 s lead-in in the first segment must not reach speech or
        // shift the captions. The fixture's tone begins at the In mark.
        let speechClip = try media.clip(from: 5.25, to: 6.75)
        let speech = Encoder(fileSpeechTool: nil) { file, _ in
            let pcm = try AVAudioFile(forReading: file)
            precondition(abs(Double(pcm.length) / pcm.processingFormat.sampleRate - 1.5) < 0.02)
            let buffer = AVAudioPCMBuffer(pcmFormat: pcm.processingFormat, frameCapacity: 4000)!
            try pcm.read(into: buffer)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            precondition(samples.contains { abs($0) > 0.05 })
            return [SpeechCue(start: 0.1, end: 0.75, text: "Marked audio")]
        }
        fetched = []
        let captioned = try speech.encodeClip(speechClip, profile: profile, destination: folder,
                                              captions: .threeSeconds, read: load) { _, _ in }
        precondition(fetched == requested)
        try previewTest(media, profile: profile, folder: folder)
        print(output.path)
        print(captioned.path)
    }

    static func previewTest(_ media: HLSVideo, profile: EncodeProfile, folder: URL) throws {
        let destination = folder.appendingPathComponent("preview")
        let preview = ClipPreview()
        let range = ClipSelection(recording: media.id, start: 5.25, end: 6.75)
        let recipe = ClipRecipe(selection: range, profile: profile, captions: .ms125)
        let edited = ClipRecipe(selection: range, profile: profile, captions: .oneSecond)
        func wait() throws {
            let deadline = Date().addingTimeInterval(15)
            while preview.progress != nil && Date() < deadline {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            if let error = preview.error { throw EncodeError.message(error) }
            precondition(preview.progress == nil)
        }
        let worker = Encoder(fileSpeechTool: nil) { _, _ in
            [SpeechCue(start: 0.1, end: 0.4, text: "One"), SpeechCue(start: 0.45, end: 0.7, text: "two")]
        }
        let read: (URL) throws -> Data = { try Data(contentsOf: folder.appendingPathComponent($0.lastPathComponent)) }
        preview.start(video: media, recipe: recipe, captionsOnly: false, destination: destination, read: read)
        preview.stop()
        let plain = ClipRecipe(selection: range, profile: profile, captions: nil)
        preview.start(video: media, recipe: plain, captionsOnly: false, destination: destination, encoder: worker, read: read)
        try wait()
        precondition(preview.matches(plain))
        preview.start(video: media, recipe: recipe, captionsOnly: true, destination: destination,
                      read: { _ in throw EncodeError.message("Refetched clip to add speech") })
        try wait()
        precondition(preview.pages.count == 2 && preview.player == nil && !preview.matches(recipe))
        preview.regroup(.oneSecond)
        precondition(preview.pages.count == 1 && preview.pages[0].words.map(\.text) == ["One", "two"])
        // The render must use the same cached speech and segments, even offline.
        preview.start(video: media, recipe: edited, captionsOnly: false, destination: destination,
                      read: { _ in throw EncodeError.message("Fetched segments twice") })
        try wait()
        precondition(preview.matches(edited) && !preview.matches(recipe))
        precondition((try? preview.save(recipe, destination: destination)) == nil)
        let temp = (preview.player!.currentItem!.asset as! AVURLAsset).url
        let bytes = try Data(contentsOf: temp)
        let published = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        precondition(!published.contains(where: { $0.hasSuffix(".mp4") }))
        let saved = try preview.save(edited, destination: destination)
        preview.stop()
        let savedData = try Data(contentsOf: saved)
        precondition(bytes == savedData && !FileManager.default.fileExists(atPath: temp.path))
    }
}
