import Foundation

// Both the editor and queued clips retain the private file until their last use.
final class StreamSnapshot {
    let file: URL
    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        file = directory.appendingPathComponent("snapshot.mp4")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
}

struct HLSVariant: Hashable {
    let url: URL
    let label: String
    let bandwidth: Int
    var frameRate: Double? = nil
    var formatID: String? = nil
    var parentQuality: String? = nil
}

struct HLSVideo {
    let id = UUID()
    struct Segment {
        let url: URL
        let start: Double
        let end: Double
        let initialization: URL?
        let period: Int
        var snapshot: StreamSnapshot? = nil
    }
    let segments: [Segment]
    var duration: Double { segments.last?.end ?? 0 }

    func initialSelection(at time: Double) -> ClosedRange<Double> {
        let start = time > 0 && time < duration ? time : 0
        return start...min(start + 30, duration)
    }

    func segment(at time: Double) -> Segment? {
        guard time >= 0, time <= duration else { return nil }
        return segments.last { $0.start <= time }
    }

    func clip(from start: Double, to end: Double) throws -> HLSClip {
        guard start >= 0, end <= duration, end > start else {
            throw EncodeError.message("Mark an out point after the in point.")
        }
        let selected = segments.filter { $0.end > start && $0.start < end }
        guard let first = selected.first, selected.last?.period == first.period else {
            throw EncodeError.message("Choose a range within one continuous section of the recording.")
        }
        return HLSClip(parts: (first.initialization.map { [$0] } ?? []) + selected.map(\.url),
                       fragmented: first.initialization != nil || first.snapshot != nil,
                       offset: start - first.start, duration: end - start, snapshot: first.snapshot)
    }
}

struct HLSClip {
    let parts: [URL]
    var formatOptions: [String] { ["-protocol_whitelist", "file", "-f", fragmented ? "mov" : "mpegts"] }
    var trimOptions: [String] { ["-ss", String(offset), "-t", String(duration)] }
    let fragmented: Bool
    let offset: Double
    let duration: Double
    var snapshot: StreamSnapshot? = nil
}

enum HLS {
    static func source(_ text: String, relativeTo base: URL? = nil) throws -> URL {
        guard !text.isEmpty, let url = URL(string: text, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw EncodeError.message("Use an HTTPS playlist with HTTPS media links.")
        }
        return url
    }

    static func fetch(_ url: URL) async throws -> (Data, URL) {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let final = response.url, final.scheme == "https", !data.isEmpty else {
            throw EncodeError.message("Source unavailable. Try a fresh playlist URL.")
        }
        return (data, final)
    }

    static func lines(_ url: URL) async throws -> (lines: [String], base: URL) {
        let (data, base) = try await fetch(url)
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.first == "#EXTM3U" else { throw EncodeError.message("Expected an HLS playlist.") }
        return (lines, base)
    }

    // Commas inside quoted CODECS and URI values are not delimiters.
    static func attributes(_ line: String) -> [String: String] {
        var quoted = false
        var result = [String: String]()
        for field in line.drop(while: { $0 != ":" }).dropFirst().split(whereSeparator: {
            if $0 == "\"" { quoted.toggle() }
            return !quoted && $0 == ","
        }) {
            let pair = field.split(separator: "=", maxSplits: 1)
            if pair.count == 2 {
                result[String(pair[0])] = String(pair[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return result
    }

    static func variants(_ lines: [String], base: URL) throws -> [HLSVariant] {
        let separate = Set(lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") }.compactMap { line -> String? in
            let a = attributes(line)
            return a["TYPE"] == "AUDIO" && a["URI"] != nil ? a["GROUP-ID"] : nil
        })
        var choices = [HLSVariant]()
        for (line, path) in zip(lines, lines.dropFirst()) where line.hasPrefix("#EXT-X-STREAM-INF:") {
            let a = attributes(line)
            if let audio = a["AUDIO"], separate.contains(audio) { continue }
            guard !path.hasPrefix("#"), let rate = Int(a["BANDWIDTH"] ?? ""), rate > 0 else { continue }
            let title = a["RESOLUTION"] ?? "Stream"
            choices.append(HLSVariant(url: try source(path, relativeTo: base),
                                      label: "\(title) · \(rate / 1000) kbps", bandwidth: rate, frameRate: Double(a["FRAME-RATE"] ?? "")))
        }
        if choices.isEmpty {
            guard !lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) else {
                throw EncodeError.message("Choose a video playlist with embedded audio, not separate tracks.")
            }
            return [HLSVariant(url: base, label: "Original", bandwidth: 0)]
        }
        return choices.sorted { $0.bandwidth > $1.bandwidth }
    }

    static func media(_ lines: [String], base: URL, twitchArchive: Bool = false) throws -> HLSVideo {
        let event = twitchArchive && lines.contains("#EXT-X-PLAYLIST-TYPE:EVENT")
            && lines.contains("#EXT-X-MEDIA-SEQUENCE:0")
        guard event || lines.contains("#EXT-X-ENDLIST") else {
            throw EncodeError.message("Use a finished recording, not a live playlist.")
        }
        var segments = [HLSVideo.Segment]()
        var length: Double?
        var initialization: URL?
        var period = 0
        let invalid = EncodeError.message("Incomplete or invalid HLS recording.")
        for line in lines {
            if line.hasPrefix("#EXTINF:") {
                guard length == nil, let value = Double(line.dropFirst(8).prefix { $0 != "," }),
                      value > 0, value <= 86400 else { throw invalid }
                length = value
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let a = attributes(line)
                guard let path = a["URI"], a["BYTERANGE"] == nil else { throw invalid }
                initialization = try source(path, relativeTo: base)
                period += 1
            } else if line == "#EXT-X-DISCONTINUITY" {
                period += 1
            } else if line.hasPrefix("#EXT-X-BYTERANGE") || line == "#EXT-X-GAP" ||
                        (line.hasPrefix("#EXT-X-KEY:") && attributes(line)["METHOD"] != "NONE") {
                throw EncodeError.message("Encrypted, byte-range or incomplete playlists are not supported.")
            } else if !line.hasPrefix("#") && !line.isEmpty {
                guard let value = length else { throw invalid }
                let start = segments.last?.end ?? 0
                segments.append(.init(url: try source(line, relativeTo: base), start: start, end: start + value,
                                      initialization: initialization, period: period))
                length = nil
            }
        }
        guard length == nil, !segments.isEmpty else { throw invalid }
        return HLSVideo(segments: segments)
    }
}
