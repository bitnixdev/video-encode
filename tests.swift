import Foundation

@main
struct EngineTests {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { fatalError("tests AUDIO_VIDEO SILENT_VIDEO PORTRAIT_VIDEO") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("video-encode-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = try ProfileStore.decode(Data(contentsOf: URL(fileURLWithPath: "profiles.json")))
        let input = URL(fileURLWithPath: args[1])
        let silent = URL(fileURLWithPath: args[2])
        func check(_ condition: Bool, _ message: String) {
            if !condition { fatalError(message) }
        }
        func duration(_ output: URL) throws -> Double {
            let p = Process()
            p.executableURL = Encoder().ffprobe
            p.arguments = ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", output.path]
            let pipe = Pipe(); p.standardOutput = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return Double(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        check(EncodingProgress.percent(0) == 0, "Initial percentage")
        check(EncodingProgress.percent(0.5) == 50, "Single-file percentage")
        check(EncodingProgress.percent(1) == 99, "Reserve completion until publication")
        check(EncodingProgress.percent(.nan) == 0, "Invalid progress")
        check(EncodingProgress.percent(-1) == 0, "Negative progress")
        check(EncodingProgress.percent(1e100) == 99, "Overflow-safe progress")
        check(profiles.map(\.height) == [720, 1080, 720, 720, 480, 480, 480, 1280], "Profile heights")
        check(profiles.compactMap(\.byteLimit) == [20_000_000, 50_000_000, 8_000_000], "Upload limits")
        check(profiles.map(\.frameRate) == [nil, nil, 30, 30, 24, 20, 20, 30], "Profile frame rates")
        let mobile = profiles.first { $0.id == "discord-mobile" }!
        let gif = profiles.first { $0.id == "gif" }!
        let gifHQ = profiles.first { $0.id == "gif-hq" }!
        check(mobile.audioBitrate == 64_000 && mobile.videoBitrateCeiling == 400_000, "Mobile bitrate budget")
        func probeStreams(_ output: URL) throws -> [[String: Any]] {
            let probe = Process()
            probe.executableURL = Encoder().ffprobe
            probe.arguments = ["-v", "error", "-show_entries", "stream=codec_type,codec_name,width,height,avg_frame_rate,r_frame_rate,pix_fmt,profile,sample_rate,channels", "-of", "json", output.path]
            let probePipe = Pipe(); probe.standardOutput = probePipe
            try probe.run()
            let probeData = probePipe.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            let info = try JSONSerialization.jsonObject(with: probeData) as! [String: Any]
            return info["streams"] as! [[String: Any]]
        }
        for profile in profiles {
            var updates = 0
            let output = try Encoder().encode(input, profile: profile, destination: root) { _, value in
                check((0...1).contains(value), "Progress range")
                updates += 1
            }
            check(output.pathExtension == profile.fileExtension, "Output extension for \(profile.id)")
            check(updates > 1, "No ffmpeg progress updates for \(profile.id)")
            check(try duration(output) >= 7.9, "Video was truncated for \(profile.id)")
            let size = (try FileManager.default.attributesOfItem(atPath: output.path)[.size] as! NSNumber).int64Value
            check(size > 0, "Empty output for \(profile.id)")
            if let limit = profile.byteLimit { check(size < limit, "Oversized output") }
            if profile.id == "discord-mobile" { check(size < 600_000, "Mobile data budget for 8-second clip") }
            if profile.id == "x-post" {
                let streams = try probeStreams(output)
                check(streams.count == 2 && streams[0]["profile"] as? String == "High" &&
                      streams[0]["avg_frame_rate"] as? String == "30/1", "X video settings")
                check(streams[1]["profile"] as? String == "LC" && streams[1]["sample_rate"] as? String == "48000" &&
                      streams[1]["channels"] as? Int == 2, "X audio settings")
                let muted = try Encoder().encode(silent, profile: profile, destination: root) { _, _ in }
                check(try probeStreams(muted).count == 1, "X silent video")
            }
            if profile.fileExtension == "gif" {
                let streams = try probeStreams(output)
                check(streams.count == 1 && streams[0]["codec_name"] as? String == "gif", "GIF stream for \(profile.id)")
                check(streams[0]["width"] as? Int == 320 && streams[0]["height"] as? Int == 240, "GIF no-upscale dimensions for \(profile.id)")
                check(streams[0]["r_frame_rate"] as? String == "20/1", "GIF frame rate for \(profile.id)")
            }
            print("PASS \(profile.id): \(size) bytes")
        }
        let portraitInput = URL(fileURLWithPath: args[3])
        let portrait = try Encoder().encode(portraitInput, profile: mobile, destination: root) { _, _ in }
        let stream = try probeStreams(portrait)[0]
        check(stream["height"] as? Int == 480, "Mobile height cap")
        check(stream["avg_frame_rate"] as? String == "24/1", "Mobile frame rate")
        check(stream["codec_name"] as? String == "h264" && stream["pix_fmt"] as? String == "yuv420p", "Mobile compatibility")
        for gifProfile in [gif, gifHQ] {
            let portraitGIF = try Encoder().encode(portraitInput, profile: gifProfile, destination: root) { _, _ in }
            let gifStream = try probeStreams(portraitGIF)[0]
            check(gifStream["codec_name"] as? String == "gif", "Portrait GIF codec for \(gifProfile.id)")
            check(gifStream["height"] as? Int == 480 && gifStream["width"] as? Int == 426, "Portrait GIF height cap for \(gifProfile.id)")
            check(gifStream["r_frame_rate"] as? String == "20/1", "Portrait GIF frame rate for \(gifProfile.id)")
            let oddGIF = try Encoder().encode(silent, profile: gifProfile, destination: root) { _, _ in }
            let oddStream = try probeStreams(oddGIF)[0]
            check(oddStream["width"] as? Int == 320 && oddStream["height"] as? Int == 240, "Odd-sized GIF dimensions for \(gifProfile.id)")
        }
        let small = EncodeProfile(id: "small", title: "Test budget", detail: "", height: 240, byteLimit: 400_000)
        let limited = try Encoder().encode(input, profile: small, destination: root) { _, _ in }
        let limitedSize = (try FileManager.default.attributesOfItem(atPath: limited.path)[.size] as! NSNumber).int64Value
        check(limitedSize < 400_000, "Size-targeted encoding exceeded budget")
        check(try duration(limited) >= 7.9, "Size-targeted encoding truncated video")
        _ = try Encoder().encode(silent, profile: profiles[0], destination: root) { _, _ in }
        // Repeated names never overwrite a previous output.
        let again = try Encoder().encode(silent, profile: profiles[0], destination: root) { _, _ in }
        check(FileManager.default.fileExists(atPath: again.path), "Repeated output missing")
        let cancelled = Encoder()
        cancelled.cancel()
        do {
            _ = try cancelled.encode(input, profile: small, destination: root) { _, _ in }
            fatalError("Pre-cancel unexpectedly succeeded")
        } catch EncodeError.cancelled {}
        let active = Encoder()
        do {
            _ = try active.encode(input, profile: profiles[0], destination: root) { phase, _ in
                if phase == "Encoding" { active.cancel() }
            }
            fatalError("Active cancellation unexpectedly succeeded")
        } catch EncodeError.cancelled {}
        let activeGifski = Encoder()
        do {
            _ = try activeGifski.encode(input, profile: gifHQ, destination: root) { phase, value in
                if phase == "Encoding GIF" && value > 0 { activeGifski.cancel() }
            }
            fatalError("Active gifski cancellation unexpectedly succeeded")
        } catch EncodeError.cancelled {}
        do {
            _ = try Encoder().encode(root.appendingPathComponent("missing.mov"), profile: small, destination: root) { _, _ in }
            fatalError("Missing file unexpectedly succeeded")
        } catch EncodeError.message {}
        let impossible = EncodeProfile(id: "tiny", title: "Tiny", detail: "", height: 240, byteLimit: 100)
        do {
            _ = try Encoder().encode(input, profile: impossible, destination: root) { _, _ in }
            fatalError("Impossible budget unexpectedly succeeded")
        } catch EncodeError.message {}
        check(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".video-encode-") }, "Temporary files leaked")
        print("PASS budget, silent/odd video, repeated names, cancellation, failure, and cleanup")
    }
}
