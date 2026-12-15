import Foundation

// Only the original address belongs on the clipboard. Resolved CDN links
// can contain short-lived signatures, so re-resolve them on every import.
struct ClipSettings: Codable, Equatable {
    let version: Int
    let address: String
    let quality: String
    let start: Double
    let end: Double
    let cursor: Double
    let zoom: Double
    let jump: String
    let profileID: String
    let spokenCaptions: Bool
    let captionWindow: CaptionWindow
    var parentQuality: String? = nil

    static func decode(_ text: String, profiles: [String]) throws -> Self {
        guard text.utf8.count <= 65536,
              let settings = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              settings.version == 1, settings.start >= 0, settings.end > settings.start,
              settings.cursor >= 0, [5, 60, 300, 3600].contains(settings.zoom) else {
            throw EncodeError.message("Copy valid clip settings to the clipboard first.")
        }
        _ = try HLS.source(settings.address)
        guard profiles.contains(settings.profileID) else {
            throw EncodeError.message("The copied export preset is unavailable. Restore it before importing.")
        }
        return settings
    }

    func select(_ choices: [HLSVariant], resolver: Bool = false) throws -> HLSVariant {
        let key = resolver ? parentQuality ?? quality : quality
        let matches = choices.filter { $0.qualityKey == key }
        guard matches.count == 1, let match = matches.first else {
            throw EncodeError.message("The copied source quality is unavailable or ambiguous.")
        }
        return match
    }

    func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= 65536 else { throw EncodeError.message("Clip settings are too large to copy.") }
        return String(decoding: data, as: UTF8.self)
    }
}

extension HLSVariant {
    var qualityKey: String {
        if let formatID { return "format:\(formatID)" }
        return "\(label):\(bandwidth):\(frameRate ?? 0)"
    }
}
