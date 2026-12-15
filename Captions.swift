import Foundation

enum CaptionWindow: Int, CaseIterable, Codable {
    case ms25 = 25, ms125 = 125, ms250 = 250, halfSecond = 500, threeQuarters = 750
    case oneSecond = 1000, ms1500 = 1500, twoSeconds = 2000, threeSeconds = 3000

    var label: String { rawValue < 1000 ? "\(rawValue) ms" : String(format: "%g s", Double(rawValue) / 1000) }
}

/// ASS wraps each page inside the horizontal margins. Keep the entire page
/// in one event so wrapped words share the same highlighting and motion clock.
enum Captions {
    // A break in speech clears the page independently of its time budget.
    private static func paused(_ gap: Double) -> Bool { (gap * 1000).rounded() > 500 }

    struct Page {
        let start: Double
        let end: Double
        let words: [SpeechCue]
    }

    static func pages(_ cues: [SpeechCue], duration: Double, window: CaptionWindow) throws -> [Page] {
        var pages: [[SpeechCue]] = [], page: [SpeechCue] = []
        for cue in cues where cue.start.isFinite && cue.end.isFinite && cue.start < duration {
            let start = max(0, cue.start), end = min(duration, cue.end)
            let words = cue.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard end > start, !words.isEmpty else { continue }
            if let first = page.first, let last = page.last,
               (1000 * (end - first.start)).rounded() > Double(window.rawValue) || paused(start - last.end) {
                pages.append(page)
                page.removeAll(keepingCapacity: true)
            }
            // Even a word (or indivisible timed phrase) longer than the budget
            // gets one complete page rather than being clipped or repeated.
            page.append(SpeechCue(start: start, end: end, text: words))
        }
        if !page.isEmpty { pages.append(page) }
        guard !pages.isEmpty else {
            throw EncodeError.message("No timed speech was recognized. Try a clearer recording or turn off spoken captions.")
        }
        var result = [Page]()
        var previousEnd = 0.0
        for (i, line) in pages.enumerated() {
            // Inside a phrase, lead in briefly. After a genuine silence the
            // outgoing line has already faded; stay blank until speech resumes.
            let afterPause = i > 0 && paused(line[0].start - pages[i-1].last!.end)
            let start = max(previousEnd, line[0].start - (afterPause ? 0 : 0.08))
            let next = i+1 < pages.count ? pages[i+1][0].start : duration
            let spokenEnd = line.last!.end
            // A short split must still leave part of the gap caption-free.
            let splitsNext = i+1 < pages.count && paused(next - spokenEnd)
            let tail = splitsNext ? min(0.14, (next - spokenEnd) / 2) : 0.14
            let end = min(next, spokenEnd + tail)
            guard end - start >= 0.01 else { continue }
            previousEnd = end
            result.append(Page(start: start, end: end, words: line))
        }
        return result
    }

    static func script(_ cues: [SpeechCue], duration: Double, y: Int, window: CaptionWindow = .halfSecond) throws -> String {
        func timestamp(_ seconds: Double) -> String {
            let cs = Int((seconds * 100).rounded())
            return String(format: "%d:%02d:%02d.%02d", cs/360000, cs/6000%60, cs/100%60, cs%100)
        }
        var script = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1280
        PlayResY: 720
        WrapStyle: 0
        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Caption,Helvetica Neue,44,&H00AAAAAA,&H00AAAAAA,&H00101010,&H00000000,-1,0,0,0,100,100,0,0,1,2,0,2,60,60,0,1
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """
        for page in try pages(cues, duration: duration, window: window) {
            let start = page.start, end = page.end, line = page.words
            let ms = Int((end - start) * 1000), fade = min(140, ms/3)
            let motion = #"{\move(640,\#(y),640,\#(y-8),\#(ms-fade),\#(ms))\fad(\#(min(55, ms/4)),\#(fade))}"#
            let words = line.map { cue -> String in
                let on = max(0, Int((cue.start-start)*1000)), off = max(on+1, Int((cue.end-start)*1000))
                return coloredText(cue.text, on: on, off: off)
            }.joined(separator: " ")
            script += "Dialogue: 0,\(timestamp(start)),\(timestamp(end)),Caption,,0,0,0,,\(motion)\(words)\n"
        }
        return script
    }

    private static func coloredText(_ text: String, on: Int, off: Int) -> String {
        let active = #"{\1c&HAAAAAA&\t(\#(on),\#(on+1),\1c&HFFFFFF&)\t(\#(off),\#(off+1),\1c&HAAAAAA&)}"#
        let neutral = #"{\1c&HAAAAAA&}"#
        let safe = text.replacingOccurrences(of: "\\", with: "＼")
            .replacingOccurrences(of: "{", with: "｛").replacingOccurrences(of: "}", with: "｝")
        var result = "", previous: Bool?
        for character in safe {
            let spoken = !character.isPunctuation && !character.isWhitespace
            if previous != spoken { result += spoken ? active : neutral; previous = spoken }
            result.append(character)
        }
        return result
    }
}
