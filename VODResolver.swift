import Foundation

struct StreamSource {
    let channel: URL

    init?(_ arguments: [String]) {
        guard arguments.count == 4, arguments[1] == "--clip-stream",
              ["kick", "twitch"].contains(arguments[2]),
              arguments[3].range(of: #"^[a-zA-Z0-9_-]{1,64}\z"#, options: .regularExpression) != nil else { return nil }
        let host = arguments[2] == "kick" ? "kick.com" : "www.twitch.tv"
        channel = URL(string: "https://\(host)/\(arguments[3])")!
    }

    // Ask for this broadcast's archive, never the channel's most recent past video.
    func archive() async throws -> URL? {
        guard channel.host == "www.twitch.tv" else { return nil }
        var request = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("kimne78kx3ncx6brgo4mv6wki5h1ko", forHTTPHeaderField: "Client-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": "{user(login:\"\(channel.lastPathComponent)\"){stream{archiveVideo{id}}}}"
        ])
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let data = root["data"] as? [String: Any], let user = data["user"] as? [String: Any],
              let stream = user["stream"] as? [String: Any], let video = stream["archiveVideo"] as? [String: Any],
              let id = video["id"] as? String, id.range(of: #"^[0-9]{1,20}\z"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://www.twitch.tv/videos/\(id)")
    }
}

enum VODResolver {
    private static let endpoint = URL(string: "https://a7sovyxb55dc4kkbojls7yxgby0fvvci.lambda-url.us-west-2.on.aws/")!

    // Never forward a pasted URL, query string or signed playlist to the resolver.
    static func request(for url: URL) throws -> URL? {
        let parts = url.pathComponents.filter { $0 != "/" }
        let service: String
        let id: String
        let invalid = EncodeError.message("Paste a Twitch video or YouTube watch link, or a direct HTTPS playlist.")
        switch url.host?.lowercased() {
        case "twitch.tv", "www.twitch.tv", "m.twitch.tv":
            guard parts.count == 2, parts.first == "videos",
                  parts[1].range(of: "^[0-9]{1,20}\\z", options: .regularExpression) != nil else { throw invalid }
            service = "twitch"
            id = parts[1]
        case "youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be":
            service = "youtube"
            if url.host?.lowercased() == "youtu.be", parts.count == 1 {
                id = parts[0]
            } else if parts == ["watch"] {
                id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value ?? ""
            } else if parts.count == 2, ["live", "shorts", "embed"].contains(parts[0]) {
                id = parts[1]
            } else { throw invalid }
            guard id.range(of: "^[A-Za-z0-9_-]{11}\\z", options: .regularExpression) != nil else { throw invalid }
        default: return nil
        }
        return endpoint.appendingPathComponent(service).appendingPathComponent(id)
    }

    // Parse the original share link locally, never the signed playlist URL.
    static func timestamp(in url: URL) -> Double? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = parts.queryItems ?? []
        let fragment = parts.fragment?.split(separator: "&").first { $0.hasPrefix("t=") }
            .map { String($0.dropFirst(2)) }
        guard let value = items.first(where: { $0.name == "t" })?.value
                ?? items.first(where: { $0.name == "start" })?.value ?? fragment,
              !value.isEmpty, value.utf8.count <= 32 else { return nil }
        if value.range(of: #"^[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil {
            return Double(value)
        }
        guard value.range(of: #"^(?:[0-9]+h)?(?:[0-9]+m)?(?:[0-9]+(?:\.[0-9]+)?s)?\z"#,
                          options: .regularExpression) != nil else { return nil }
        var remaining = value[...]
        var seconds = 0.0
        for (unit, scale) in [("h", 3600.0), ("m", 60.0), ("s", 1.0)] {
            if let index = remaining.firstIndex(of: Character(unit)) {
                guard let amount = Double(remaining[..<index]) else { return nil }
                seconds += amount * scale
                remaining = remaining[remaining.index(after: index)...]
            }
        }
        return seconds
    }

    private struct Response: Decodable {
        let formats: [Format]?
        let is_live: Bool?
    }

    private struct Format: Decodable {
        let url: String?
        let `protocol`: String?
        let vcodec: String?
        let acodec: String?
        let format_id: String?
        let height: Int?
        let fps: Double?
        let tbr: Double?
    }

    static func variants(from data: Data, twitchArchive: Bool = false) throws -> [HLSVariant] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        if response.is_live == true && !twitchArchive { throw EncodeError.message("Use a finished recording, not a live stream.") }
        var seen = Set<URL>()
        var variants = [(height: Int, stream: HLSVariant)]()
        for format in response.formats ?? [] {
            guard format.vcodec != "none", format.acodec != "none",
                  format.format_id?.lowercased().contains("audio_only") != true,
                  let path = format.url, let url = try? HLS.source(path),
                  format.protocol == "m3u8_native" || format.protocol == "m3u8" || url.pathExtension.lowercased() == "m3u8",
                  seen.insert(url).inserted else { continue }
            let height = format.height ?? 0
            let fps = format.fps ?? 0
            let label = height > 0 ? "\(height)p" + (fps > 0 ? String(format: "%.0f", fps) : "") : format.format_id ?? "Original"
            let rate = Int(min(1_000_000, max(0, format.tbr ?? 0)))
            variants.append((height, HLSVariant(url: url, label: label + (rate > 0 ? " · \(rate) kbps" : ""), bandwidth: rate * 1000, frameRate: format.fps, formatID: format.format_id)))
        }
        guard !variants.isEmpty else {
            throw EncodeError.message("No compatible HLS video with embedded audio found. Try a direct playlist URL.")
        }
        return variants.sorted {
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.stream.bandwidth > $1.stream.bandwidth
        }.map(\.stream)
    }

    static func resolve(_ request: URL) async throws -> [HLSVariant] {
        do {
            var lookup = URLRequest(url: request, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            lookup.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: lookup)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            return try variants(from: data, twitchArchive: request.path.hasPrefix("/twitch/"))
        } catch let error as EncodeError { throw error }
        catch { throw EncodeError.message("Could not resolve this VOD. Check that it’s public or paste a direct HLS URL.") }
    }
}
