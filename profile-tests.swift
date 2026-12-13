import Foundation

@main
struct ProfileTests {
    static func main() throws {
        let defaultsURL = URL(fileURLWithPath: "profiles.json")
        let data = try Data(contentsOf: defaultsURL)
        let document = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let originals = document["profiles"] as! [[String: Any]]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("profiles.json")
        let store = try ProfileStore(defaultsURL: defaultsURL, configurationURL: config)
        precondition(store.profiles.count == originals.count && store.warning == nil)
        precondition(store.profiles[5].id == "gif" && store.profiles[5].fileExtension == "gif" && store.profiles[5].detail == "2-pass GIF · up to 480p / 20 fps")
        precondition(store.profiles[6].id == "gif-hq" && store.profiles[6].fileExtension == "gif" && store.profiles[6].detail == "gifski quality 90 · up to 480p / 20 fps")
        func encode(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        func reject(_ object: [String: Any]) throws {
            do {
                _ = try ProfileStore.decode(encode(object))
                fatalError("Accepted invalid profile document")
            } catch is EncodeError {} catch is DecodingError {}
        }
        try reject(["version": 2, "profiles": originals])
        try reject(["version": 1, "profiles": []])
        try reject(["version": 1, "profiles": [originals[0], originals[0]]])
        try reject(["version": 1, "profiles": originals, "typo": true])
        for (field, value) in [("id", "../bad" as Any), ("title", "" as Any), ("maxHeight", 0 as Any),
                               ("frameRate", 0 as Any), ("maxHeigth", 720 as Any)] {
            var profile = originals[0]; profile[field] = value
            try reject(["version": 1, "profiles": [profile]])
        }
        for (field, value) in [("mode", "unknown" as Any), ("crf", 52 as Any), ("crf", 0 as Any), ("preset", "typo" as Any),
                               ("audioBitrate", -1 as Any), ("maxBytes", 8000000 as Any), ("quality", 90 as Any),
                               ("statsMode", "diff" as Any), ("dither", "bayer" as Any), ("typo", true as Any)] {
            var profile = originals[0]
            var encoding = profile["encoding"] as! [String: Any]; encoding[field] = value
            profile["encoding"] = encoding
            try reject(["version": 1, "profiles": [profile]])
        }
        for field in ["audioBitrate", "preset"] {
            var profile = originals[0]
            var encoding = profile["encoding"] as! [String: Any]; encoding[field] = nil
            profile["encoding"] = encoding
            try reject(["version": 1, "profiles": [profile]])
        }
        for (field, value) in [("maxBytes", 0 as Any), ("maxVideoBitrate", Int.max as Any), ("crf", 23 as Any),
                               ("quality", 80 as Any), ("statsMode", "diff" as Any)] {
            var profile = originals[2]
            var encoding = profile["encoding"] as! [String: Any]; encoding[field] = value
            profile["encoding"] = encoding
            try reject(["version": 1, "profiles": [profile]])
        }
        // Validate gif mode constraints and optional defaults.
        for (field, value) in [("statsMode", "single" as Any), ("dither", "unknown" as Any),
                               ("quality", 90 as Any), ("crf", 23 as Any), ("audioBitrate", 96000 as Any),
                               ("preset", "slow" as Any), ("maxBytes", 8000000 as Any)] {
            var profile = originals[5]
            var encoding = profile["encoding"] as! [String: Any]; encoding[field] = value
            profile["encoding"] = encoding
            try reject(["version": 1, "profiles": [profile]])
        }
        for value in [nil as Any?, 0 as Any?, 51 as Any?] {
            var profile = originals[5]
            profile["frameRate"] = value
            try reject(["version": 1, "profiles": [profile]])
        }
        var minimalGIF = originals[5]
        minimalGIF["encoding"] = ["mode": "gif"]
        let decodedMinimalGIF = try ProfileStore.decode(encode(["version": 1, "profiles": [minimalGIF]]))
        precondition(decodedMinimalGIF[0].mode == .gif(statsMode: "diff", dither: "sierra2_4a"))
        // Validate gifski mode constraints.
        for (field, value) in [("quality", 0 as Any), ("quality", 101 as Any),
                               ("statsMode", "diff" as Any), ("dither", "bayer" as Any),
                               ("crf", 23 as Any), ("audioBitrate", 96000 as Any), ("preset", "slow" as Any)] {
            var profile = originals[6]
            var encoding = profile["encoding"] as! [String: Any]; encoding[field] = value
            profile["encoding"] = encoding
            try reject(["version": 1, "profiles": [profile]])
        }
        var missingQuality = originals[6]
        missingQuality["encoding"] = ["mode": "gifski"]
        try reject(["version": 1, "profiles": [missingQuality]])
        for value in [nil as Any?, 0 as Any?, 51 as Any?] {
            var profile = originals[6]
            profile["frameRate"] = value
            try reject(["version": 1, "profiles": [profile]])
        }
        var post = originals.first { $0["id"] as? String == "x-post" }!
        post["encoding"] = ["mode": "xPost", "crf": 23]
        try reject(["version": 1, "profiles": [post]])
        var mobile = originals[4]
        mobile["frameRate"] = nil
        mobile["title"] = "Custom mobile"
        mobile["maxHeight"] = 360
        let changed = try encode(["version": 1, "profiles": [mobile, originals[0]]])
        let target = root.appendingPathComponent("managed.json")
        try changed.write(to: target)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        store.reload()
        precondition(store.profiles.map(\.id) == ["discord-mobile", "720p"])
        precondition(store.profiles[0].frameRate == nil)
        precondition(store.profiles[0].detail.contains("360p"))
        precondition(store.warning == nil)
        let snapshot = store.profiles[0]
        try Data("{broken".utf8).write(to: target)
        store.reload()
        precondition(store.warning != nil && store.profiles[0].height == 360)
        // Home Manager replaces a symlink on activation; re-read the pathname.
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: defaultsURL.standardizedFileURL)
        store.reload()
        precondition(store.warning == nil && store.profiles.count == originals.count)
        precondition(snapshot.height == 360 && store.profiles[4].height == 480)
        try FileManager.default.removeItem(at: config)
        store.reload()
        precondition(store.warning == nil && store.profiles.count == originals.count)
        try Data("invalid".utf8).write(to: config)
        let startup = try ProfileStore(defaultsURL: defaultsURL, configurationURL: config)
        precondition(startup.warning != nil && startup.profiles.count == originals.count)
        print("PASS profile schema, validation, generated labels, reload, managed symlink replacement, last-good fallback, and snapshots")
    }
}
