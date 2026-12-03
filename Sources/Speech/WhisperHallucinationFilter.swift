// WhisperHallucinationFilter.swift
// What Whisper text to keep from audio with no voice in it.
//
// `WhisperVoicedSpeechGate` says whether a decoder window has a voice. Voiced
// windows keep everything Whisper wrote, exactly as before. Unvoiced ones
// still go to Whisper, because whispering has no pitch and a whispered
// sentence is real speech. From those, a decoding window's text is dropped
// only when it says nothing: no words at all ("...", "-", "*sigh*"), or
// nothing but the stock lines Whisper invents for silence, like "Kiitos.",
// "Kiitos kun katsoit!", "Thank you.", "you" and "Thanks for watching!".
//
// The list only ever applies to unvoiced audio, so a "kiitos" or "thank you"
// someone says out loud is voiced and always kept.

import Foundation

enum WhisperHallucinationFilter {
    /// Pinned WhisperKit 0.18, with timestamps disabled, emits one segment per
    /// 30 s decoder window. `seek` is an exact sample offset in the input;
    /// start/end are Float seconds covering the unpadded part of that window.
    /// See argmax-oss-swift e2adabbe, Core/TranscribeTask.swift window slicing
    /// and Core/Text/SegmentSeeker.swift's no-consecutive-timestamps branch.
    struct DecodedWindow: Sendable {
        let text: String
        let seek: Int
        let start: Float
        let end: Float
    }

    struct FilteredWindows: Sendable {
        var texts: [String] = []
        var droppedWindows = 0
        var voicedWindows = 0
        var unvoicedWindows = 0
    }

    static let decoderWindowSamples = 30 * 16_000

    /// Reconstruct only results that actually lose a window. Full decoder text
    /// can join tokens differently from separately rendered window text (for
    /// example Japanese without spaces), so a no-op must keep it verbatim.
    static func filterResults(
        _ results: [(text: String, windows: [DecodedWindow])],
        samples: [Float]
    ) -> FilteredWindows {
        var output = FilteredWindows()
        for result in results {
            let filtered = filterWindows(result.windows, samples: samples)
            output.texts.append(contentsOf: filtered.droppedWindows == 0 ? [result.text] : filtered.texts)
            output.droppedWindows += filtered.droppedWindows
            output.voicedWindows += filtered.voicedWindows
            output.unvoicedWindows += filtered.unvoicedWindows
        }
        return output
    }

    /// Scope audio evidence to the window that produced the words, with one
    /// pitch run's context at its edges to preserve words cut by a boundary.
    /// Remote voice in another window never exempts this window's silence.
    /// Unknown timing preserves text: it is never evidence of silence.
    static func filterWindows(_ windows: [DecodedWindow], samples: [Float]) -> FilteredWindows {
        var result = FilteredWindows()
        for window in windows {
            guard let range = sampleRange(for: window, sampleCount: samples.count) else {
                result.texts.append(window.text)
                continue
            }
            let voiced = WhisperVoicedSpeechGate.hasVoicedSpeech(samples[range])
            if voiced { result.voicedWindows += 1 } else { result.unvoicedWindows += 1 }
            if !voiced, isSilenceHallucination(window.text) {
                result.droppedWindows += 1
            } else {
                result.texts.append(window.text)
            }
        }
        return result
    }

    private static func sampleRange(for window: DecodedWindow, sampleCount: Int) -> Range<Int>? {
        guard window.seek >= 0, window.seek < sampleCount,
              window.start.isFinite, window.end.isFinite, window.end > window.start else { return nil }
        // Subtract before adding, so even malformed near-Int.max offsets do
        // not overflow. The final window ends at actual input, before padding.
        let count = min(decoderWindowSamples, sampleCount - window.seek)
        let endSample = window.seek + count
        let expectedStart = Float(window.seek) / 16_000
        let expectedEnd = expectedStart + Float(count) / 16_000
        // Match the upstream Float arithmetic, permitting only rounding at
        // this magnitude. Different timestamp/chunking semantics fail open.
        let tolerance = max(expectedStart.ulp, expectedEnd.ulp) * 2
        guard abs(window.start - expectedStart) <= tolerance,
              abs(window.end - expectedEnd) <= tolerance else { return nil }
        let context = WhisperVoicedSpeechGate.minimumVoicedSupportSamples
        let contextStart = max(0, window.seek - context)
        let contextEnd = endSample + min(context, sampleCount - endSample)
        return contextStart..<contextEnd
    }

    /// The texts to keep, one per Whisper decoding window, in order.
    static func keptWindowTexts(_ windowTexts: [String], audioIsVoiced: Bool) -> [String] {
        guard !audioIsVoiced else { return windowTexts }
        return windowTexts.filter { !isSilenceHallucination($0) }
    }

    private static let tagRegex = try! NSRegularExpression(
        pattern: #"\*[^*]*\*?|\[[^\]]*\]?|\([^)]*\)?|♪[^♪]*♪?"#
    )
    private static let sentenceSplitRegex = try! NSRegularExpression(
        pattern: #"[。！？]|[.!?…]+(?=\s|$)"#
    )

    /// Whether `text` holds nothing but stock silence lines and non-words.
    /// "Kiitos. Kiitos kun katsoit!" is; "Kiitos, nähdään huomenna." isn't.
    static func isSilenceHallucination(_ text: String) -> Bool {
        let withoutTags: String
        if containsTagMarker(text) {
            let range = NSRange(location: 0, length: (text as NSString).length)
            withoutTags = tagRegex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        } else {
            withoutTags = text
        }
        // Fast pure-ASCII path avoids NSString/ICU bridging for common Latin text.
        if isAllASCII(withoutTags) {
            return allASCIISentencesAreSilence(withoutTags)
        }
        // Split at sentence ends, but not inside "amara.org" or "1.5".
        if !containsSentenceDelimiter(withoutTags) {
            let words = normalizedWords(withoutTags[...])
            return words.isEmpty || stockLines.contains(words)
        }
        let range = NSRange(location: 0, length: (withoutTags as NSString).length)
        let splitText = sentenceSplitRegex.stringByReplacingMatches(in: withoutTags, range: range, withTemplate: "\n")
        return splitText.split(separator: "\n").allSatisfy { sentence in
            let words = normalizedWords(sentence)
            return words.isEmpty || stockLines.contains(words)
        }
    }

    private static func isAllASCII(_ text: String) -> Bool {
        for byte in text.utf8 where byte >= 0x80 { return false }
        return true
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func isASCIISentencePunct(_ byte: UInt8) -> Bool {
        byte == 0x2E || byte == 0x21 || byte == 0x3F // '.', '!', '?'
    }

    /// Evaluates `[.!?]+(?=\s|$)` sentence splits on ASCII text in a single pass.
    private static func allASCIISentencesAreSilence(_ text: String) -> Bool {
        let utf8 = text.utf8
        var segStart = utf8.startIndex
        var cursor = utf8.startIndex
        let end = utf8.endIndex
        var wordBuffer: [UInt8] = []
        wordBuffer.reserveCapacity(min(utf8.count, 128))

        func checkSegment(_ range: Range<String.UTF8View.Index>) -> Bool {
            wordBuffer.removeAll(keepingCapacity: true)
            var needsSpace = false
            var idx = range.lowerBound
            while idx < range.upperBound {
                let byte = utf8[idx]
                utf8.formIndex(after: &idx)
                let lowered: UInt8
                if byte >= 0x41 && byte <= 0x5A {
                    lowered = byte &+ 32
                } else if (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x27 {
                    lowered = byte
                } else {
                    if !wordBuffer.isEmpty { needsSpace = true }
                    continue
                }
                if needsSpace {
                    wordBuffer.append(0x20)
                    needsSpace = false
                }
                wordBuffer.append(lowered)
            }
            if wordBuffer.isEmpty { return true }
            return stockLines.contains(String(decoding: wordBuffer, as: UTF8.self))
        }

        while cursor < end {
            let byte = utf8[cursor]
            if byte == 0x0A { // '\n'
                if !checkSegment(segStart..<cursor) { return false }
                utf8.formIndex(after: &cursor)
                segStart = cursor
            } else if isASCIISentencePunct(byte) {
                let punctStart = cursor
                var punctEnd = utf8.index(after: cursor)
                while punctEnd < end && isASCIISentencePunct(utf8[punctEnd]) {
                    utf8.formIndex(after: &punctEnd)
                }
                if punctEnd == end || isASCIIWhitespace(utf8[punctEnd]) {
                    if !checkSegment(segStart..<punctStart) { return false }
                    segStart = punctEnd
                }
                cursor = punctEnd
            } else {
                utf8.formIndex(after: &cursor)
            }
        }
        return checkSegment(segStart..<end)
    }

    private static func containsTagMarker(_ text: String) -> Bool {
        for byte in text.utf8 {
            // '*', '[', '(', or lead byte 0xE2 for U+266A ('♪')
            if byte == 0x2A || byte == 0x5B || byte == 0x28 || byte == 0xE2 {
                return true
            }
        }
        return false
    }

    private static func containsSentenceDelimiter(_ text: String) -> Bool {
        for byte in text.utf8 {
            // '\n', '.', '!', '?', or UTF-8 lead bytes 0xE2 ('…'), 0xE3 ('。'), 0xEF ('！', '？')
            if byte == 0x0A || byte == 0x2E || byte == 0x21 || byte == 0x3F || byte == 0xE2 || byte == 0xE3 || byte == 0xEF {
                return true
            }
        }
        return false
    }

    private static func normalizedWords(_ text: Substring) -> String {
        // Pure-ASCII fast path: zero ObjC bridging, single UTF-8 pass.
        var isASCII = true
        for byte in text.utf8 {
            if byte >= 0x80 {
                isASCII = false
                break
            }
        }
        if isASCII {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.utf8.count)
            var needsSpace = false
            for byte in text.utf8 {
                let lowered: UInt8
                if byte >= 0x41 && byte <= 0x5A {
                    lowered = byte &+ 32
                } else if (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x27 {
                    lowered = byte
                } else {
                    if !bytes.isEmpty { needsSpace = true }
                    continue
                }
                if needsSpace {
                    bytes.append(0x20)
                    needsSpace = false
                }
                bytes.append(lowered)
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        let lowered = text.lowercased()
        var out = String.UnicodeScalarView()
        out.reserveCapacity(lowered.unicodeScalars.count)
        var needsSpace = false
        for scalar in lowered.unicodeScalars {
            let mapped: Unicode.Scalar
            if scalar.value == 0x2019 {
                mapped = "'"
            } else if isWordScalar(scalar) {
                mapped = scalar
            } else {
                if !out.isEmpty { needsSpace = true }
                continue
            }
            if needsSpace {
                out.append(" ")
                needsSpace = false
            }
            out.append(mapped)
        }
        return String(out)
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if value < 0x80 {
            return (value >= 0x61 && value <= 0x7A)
                || (value >= 0x30 && value <= 0x39)
                || value == 0x27
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber:
            return true
        default:
            return false
        }
    }

    /// Lines Whisper is known to write over silence, lowercased with
    /// punctuation removed. Matched whole sentence by sentence, never as a
    /// substring.
    static let stockLines: Set<String> = [
        // Finnish
        "kiitos", "kiitos kun katsoit", "kiitos katsomisesta", "kiitos kun kuuntelit",
        "kiitos paljon", "kiitos hei", "kiitos ja näkemiin", "tekstitys", "suomenkielinen tekstitys",
        "yhteistyössä tehtyä",
        // English
        "you", "thank you", "thank", "thanks", "thank you so much", "thank you very much",
        "thanks for watching", "thank you for watching", "thanks for listening", "thank you for listening",
        "please subscribe", "like and subscribe", "so", "bye", "bye bye", "the end", "amen",
        "subtitles by the amara org community",
        // A lone filler or "I" carries nothing even when someone whispered it.
        "i", "oh", "um", "uh", "hmm", "mm", "mmm", "mm hmm",
        // Swedish
        "tack", "tack för att du tittade", "tack för att ni tittade", "tack för att du lyssnade",
        // German
        "danke", "vielen dank", "danke fürs zuschauen", "untertitel im auftrag des zdf für funk 2017",
        "untertitel der amara org community",
        // Spanish, French, Italian, Portuguese
        "gracias", "gracias por ver el video", "subtítulos realizados por la comunidad de amara org",
        "merci", "merci d'avoir regardé", "sous titres réalisés par la communauté d'amara org",
        "grazie", "grazie per la visione", "obrigado", "obrigada",
        // Dutch, Polish, Czech
        "bedankt", "bedankt voor het kijken", "dziękuję", "dzięki za obejrzenie", "konec", "děkuji",
        // Russian, Japanese, Chinese, Korean
        "продолжение следует", "спасибо", "спасибо за просмотр",
        "ご視聴ありがとうございました", "谢谢观看", "謝謝觀看", "시청해주셔서 감사합니다",
    ]
}
