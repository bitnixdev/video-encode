import Foundation

private struct ProfileDocument: Decodable {
    let version: Int
    let profiles: [ProfileDefinition]
}

private struct ProfileDefinition: Decodable {
    let id: String
    let title: String
    let maxHeight: Int
    let frameRate: Int?
    let encoding: EncodingDefinition
}

private struct EncodingDefinition: Decodable {
    let mode: String
    let maxBytes: Int64?
    let maxVideoBitrate: Int?
    let audioBitrate: Int?
    let preset: String?
    let crf: Int?
    let statsMode: String?
    let dither: String?
    let quality: Int?
}

final class ProfileStore {
    static var configurationURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Video Encode/profiles.json")
    }
    let configurationURL: URL
    private let defaults: [EncodeProfile]
    private(set) var profiles: [EncodeProfile]
    private(set) var warning: String?

    init(defaultsURL: URL, configurationURL: URL = ProfileStore.configurationURL) throws {
        defaults = try Self.decode(Data(contentsOf: defaultsURL))
        profiles = defaults
        self.configurationURL = configurationURL
        reload()
    }

    convenience init() throws {
        guard let url = EncodeResources.file("profiles.json") else {
            throw EncodeError.message("Bundled profiles are missing. Reinstall Video Encode.")
        }
        try self.init(defaultsURL: url)
    }

    func reload() {
        do {
            profiles = try Self.decode(Data(contentsOf: configurationURL))
            warning = nil
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            profiles = defaults
            warning = nil
        } catch {
            warning = "Profiles could not be loaded: \(error.localizedDescription) Using the last valid profiles. Fix or remove the custom profiles.json and reload."
        }
    }

    static func decode(_ data: Data) throws -> [EncodeProfile] {
        func require(_ valid: Bool, _ message: String) throws {
            if !valid { throw EncodeError.message(message) }
        }
        func keys(_ object: [String: Any], allowed: Set<String>) throws {
            let unknown = Set(object.keys).subtracting(allowed)
            try require(unknown.isEmpty, "Unknown profile fields: \(unknown.sorted().joined(separator: ", ")).")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EncodeError.message("Profiles must be a JSON object.")
        }
        try keys(object, allowed: ["version", "profiles"])
        for profile in object["profiles"] as? [[String: Any]] ?? [] {
            try keys(profile, allowed: ["id", "title", "maxHeight", "frameRate", "encoding"])
            if let encoding = profile["encoding"] as? [String: Any] {
                try keys(encoding, allowed: ["mode", "maxBytes", "maxVideoBitrate", "audioBitrate", "preset", "crf",
                                             "statsMode", "dither", "quality"])
            }
        }
        let document = try JSONDecoder().decode(ProfileDocument.self, from: data)
        try require(document.version == 1, "Unsupported profiles version: \(document.version).")
        try require((1...50).contains(document.profiles.count), "Define between 1 and 50 profiles.")
        var ids = Set<String>()
        let presets: Set<String> = ["ultrafast", "superfast", "veryfast", "faster", "fast", "medium", "slow", "slower", "veryslow"]
        let gifStatsModes: Set<String> = ["diff", "full"]
        let gifDithers: Set<String> = ["bayer", "heckbert", "floyd_steinberg", "sierra2", "sierra2_4a", "sierra3", "burkes", "atkinson", "none"]
        return try document.profiles.map { definition in
            let e = definition.encoding
            try require(definition.id.range(of: "^[a-z0-9][a-z0-9-]{0,63}$", options: .regularExpression) != nil,
                        "Profile IDs must be 1–64 lowercase letters, digits, or hyphens, starting with a letter or digit.")
            try require(ids.insert(definition.id).inserted, "Duplicate profile ID: \(definition.id).")
            try require(!definition.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && definition.title.count <= 100,
                        "Profile \(definition.id) needs a title of 1–100 characters.")
            try require((2...4320).contains(definition.maxHeight), "\(definition.id): maxHeight must be 2–4320.")
            let mode: EncodeMode
            var detail: String
            switch e.mode {
            case "xPost":
                try require(definition.maxHeight == 1280 && definition.frameRate == 30,
                            "\(definition.id): xPost requires maxHeight 1280 and frameRate 30.")
                try require(e.crf == nil && e.maxBytes == nil && e.maxVideoBitrate == nil && e.audioBitrate == nil &&
                            e.preset == nil && e.statsMode == nil && e.dither == nil && e.quality == nil,
                            "\(definition.id): xPost uses fixed encoding settings.")
                mode = .xPost
                detail = "Up to 720p · 30 fps · 5 Mbit/s"
            case "quality":
                if let fps = definition.frameRate { try require((1...120).contains(fps), "\(definition.id): frameRate must be 1–120.") }
                guard let audioBitrate = e.audioBitrate, (16_000...512_000).contains(audioBitrate) else {
                    throw EncodeError.message("\(definition.id): audioBitrate must be 16000–512000.")
                }
                guard let preset = e.preset, presets.contains(preset) else {
                    throw EncodeError.message("\(definition.id): unsupported encoder preset.")
                }
                guard let crf = e.crf, (1...51).contains(crf) else {
                    throw EncodeError.message("\(definition.id): quality mode requires crf from 1–51 (lossless CRF 0 is incompatible with H.264 High).")
                }
                try require(e.maxBytes == nil && e.maxVideoBitrate == nil && e.statsMode == nil && e.dither == nil && e.quality == nil,
                            "\(definition.id): quality mode does not accept size-target or GIF settings.")
                mode = .quality(crf: crf, preset: preset, audioBitrate: audioBitrate)
                detail = "Quality CRF \(crf) · no size limit · up to \(definition.maxHeight)p"
                if let fps = definition.frameRate { detail += " / \(fps) fps" }
            case "sizeTarget":
                if let fps = definition.frameRate { try require((1...120).contains(fps), "\(definition.id): frameRate must be 1–120.") }
                guard let audioBitrate = e.audioBitrate, (16_000...512_000).contains(audioBitrate) else {
                    throw EncodeError.message("\(definition.id): audioBitrate must be 16000–512000.")
                }
                guard let preset = e.preset, presets.contains(preset) else {
                    throw EncodeError.message("\(definition.id): unsupported encoder preset.")
                }
                if let rate = e.maxVideoBitrate { try require((100_000...100_000_000).contains(rate), "\(definition.id): maxVideoBitrate must be 100000–100000000.") }
                guard let maxBytes = e.maxBytes, (100_000...10_000_000_000).contains(maxBytes) else {
                    throw EncodeError.message("\(definition.id): sizeTarget requires maxBytes from 100000–10000000000.")
                }
                try require(e.crf == nil && e.statsMode == nil && e.dither == nil && e.quality == nil,
                            "\(definition.id): sizeTarget does not accept crf or GIF settings.")
                mode = .sizeTarget(maxBytes: maxBytes, maxVideoBitrate: e.maxVideoBitrate, preset: preset, audioBitrate: audioBitrate)
                detail = "Under \(String(format: "%g", Double(maxBytes) / 1_000_000)) MB · up to \(definition.maxHeight)p"
                if let fps = definition.frameRate { detail += " / \(fps) fps" }
                if let rate = e.maxVideoBitrate { detail += " · \(rate / 1000) kbit/s" }
            case "gif":
                guard let fps = definition.frameRate, (1...50).contains(fps) else {
                    throw EncodeError.message("\(definition.id): gif mode requires frameRate from 1–50.")
                }
                let statsMode = e.statsMode ?? "diff"
                let dither = e.dither ?? "sierra2_4a"
                try require(gifStatsModes.contains(statsMode), "\(definition.id): statsMode must be diff or full.")
                try require(gifDithers.contains(dither), "\(definition.id): unsupported GIF dither.")
                try require(e.crf == nil && e.maxBytes == nil && e.maxVideoBitrate == nil && e.audioBitrate == nil && e.preset == nil && e.quality == nil,
                            "\(definition.id): gif mode does not accept MP4 or gifski settings.")
                mode = .gif(statsMode: statsMode, dither: dither)
                detail = "2-pass GIF · up to \(definition.maxHeight)p / \(fps) fps"
            case "gifski":
                guard let fps = definition.frameRate, (1...50).contains(fps) else {
                    throw EncodeError.message("\(definition.id): gifski mode requires frameRate from 1–50.")
                }
                guard let quality = e.quality, (1...100).contains(quality) else {
                    throw EncodeError.message("\(definition.id): gifski mode requires quality from 1–100.")
                }
                try require(e.crf == nil && e.maxBytes == nil && e.maxVideoBitrate == nil && e.audioBitrate == nil && e.preset == nil && e.statsMode == nil && e.dither == nil,
                            "\(definition.id): gifski mode does not accept MP4 or ffmpeg GIF settings.")
                mode = .gifski(quality: quality)
                detail = "gifski quality \(quality) · up to \(definition.maxHeight)p / \(fps) fps"
            default:
                throw EncodeError.message("\(definition.id): mode must be quality, sizeTarget, xPost, gif, or gifski.")
            }
            return EncodeProfile(id: definition.id, title: definition.title, detail: detail,
                                 height: definition.maxHeight, frameRate: definition.frameRate, mode: mode)
        }
    }
}
