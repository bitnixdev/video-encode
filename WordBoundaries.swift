import Foundation

/// Speech recognizers sometimes assign the pause between two words to one of
/// their ranges. Only refine edges of existing cues; a quiet patch inside a
/// word or a multiword cue is not evidence of an additional word boundary.
enum WordBoundaries {
    // Inspect the same mono samples (and zero-based sample clock) that Speech
    // will read. Short filter frames keep separate quiet intervals from being
    // coalesced into one frame's metadata. The slider is NOT a volume cutoff.
    static let filter = "aformat=sample_rates=16000:channel_layouts=mono,asetnsamples=n=160:p=0,asetpts=N/SR/TB,"
        + "silencedetect=n=-42dB:d=0.02,ametadata=mode=print:file=word-gaps.txt"

    static func refine(_ cues: [SpeechCue], in work: URL) throws -> [SpeechCue] {
        guard cues.count > 1 else { return cues }
        let metadata = try String(contentsOf: work.appendingPathComponent("word-gaps.txt"), encoding: .utf8)
        var gaps: [Range<Double>] = [], start: Double?
        for line in metadata.split(separator: "\n") {
            if line.hasPrefix("lavfi.silence_start=") { start = Double(line.dropFirst("lavfi.silence_start=".count)) }
            else if line.hasPrefix("lavfi.silence_end="), let lo = start,
                    let hi = Double(line.dropFirst("lavfi.silence_end=".count)), hi > lo {
                gaps.append(lo..<hi); start = nil
            }
        }
        return refine(cues, quietIntervals: gaps)
    }

    static func refine(_ cues: [SpeechCue], quietIntervals: [Range<Double>]) -> [SpeechCue] {
        var result = cues, first = 0
        // Apple's word timestamps can be quantized in roughly 60 ms steps.
        let tolerance = 0.060
        for i in cues.indices.dropFirst() {
            let left = result[i-1], right = cues[i]
            let gap = right.start - left.end
            guard gap >= -tolerance else { continue }
            while first < quietIntervals.count && quietIntervals[first].upperBound < right.start - tolerance { first += 1 }
            var best: Range<Double>?, bestDistance = Double.infinity
            for quiet in quietIntervals[first...] {
                if quiet.lowerBound > left.end + tolerance { break }
                let length = quiet.upperBound - quiet.lowerBound
                let distance = max(0, quiet.lowerBound - left.end, right.start - quiet.upperBound)
                guard length > gap, distance <= min(tolerance, length/2), distance < bestDistance,
                      quiet.lowerBound > left.start + 0.015, quiet.upperBound < right.end - 0.015 else { continue }
                best = quiet; bestDistance = distance
            }
            if let best {
                result[i-1] = SpeechCue(start: left.start, end: best.lowerBound, text: left.text)
                result[i] = SpeechCue(start: best.upperBound, end: right.end, text: right.text)
            }
        }
        return result
    }
}
