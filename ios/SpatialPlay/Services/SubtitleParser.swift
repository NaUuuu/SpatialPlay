import Foundation

/// Lightweight parser for external `.srt`, `.vtt`, and `.ass`/`.ssa` subtitle files
/// powering the Pick-Line-to-Sync visual calibrator.
enum SubtitleParser {
    static func parse(text: String, ext: String) -> [SubtitleCue] {
        let lowerExt = ext.lowercased()
        let cleaned = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if lowerExt == ".ass" || lowerExt == ".ssa" || cleaned.contains("[Events]") {
            return parseASS(cleaned)
        }
        return parseSRTorVTT(cleaned)
    }

    private static func parseSRTorVTT(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = text.components(separatedBy: "\n\n")
        var idx = 0

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }

            guard let arrowLineIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeParts = lines[arrowLineIdx].components(separatedBy: "-->")
            guard timeParts.count >= 2 else { continue }

            let startRaw = timeParts[0].trimmingCharacters(in: .whitespaces)
            let endRaw = timeParts[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
            guard let start = parseTimestamp(startRaw), let end = parseTimestamp(endRaw) else { continue }

            let textLines = lines[(arrowLineIdx + 1)...]
            let rawText = textLines.joined(separator: " ")
            let plain = stripMarkup(rawText)
            if plain.isEmpty { continue }

            cues.append(SubtitleCue(id: idx, start: start, end: max(start, end), text: plain))
            idx += 1
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var inEvents = false
        var startCol = 1
        var endCol = 2
        var textCol = 9
        var idx = 0

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.caseInsensitiveCompare("[Events]") == .orderedSame
                continue
            }
            guard inEvents else { continue }

            if line.lowercased().hasPrefix("format:") {
                let cols = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = cols.firstIndex(of: "start") { startCol = s }
                if let e = cols.firstIndex(of: "end") { endCol = e }
                if let t = cols.firstIndex(of: "text") { textCol = t }
                continue
            }

            if line.lowercased().hasPrefix("dialogue:") {
                let body = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                let fields = splitASSFields(body, maxSplits: textCol)
                guard fields.count > max(startCol, endCol, textCol) else { continue }

                guard let start = parseTimestamp(fields[startCol]),
                      let end = parseTimestamp(fields[endCol]) else { continue }

                let rawContent = fields[textCol]
                    .replacingOccurrences(of: "\\N", with: " ")
                    .replacingOccurrences(of: "\\n", with: " ")
                    .replacingOccurrences(of: "\\h", with: " ")
                let plain = stripMarkup(rawContent)
                if plain.isEmpty { continue }

                cues.append(SubtitleCue(id: idx, start: start, end: max(start, end), text: plain))
                idx += 1
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func splitASSFields(_ str: String, maxSplits: Int) -> [String] {
        var result: [String] = []
        var current = ""
        var splits = 0
        for ch in str {
            if ch == "," && splits < maxSplits {
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                splits += 1
            } else {
                current.append(ch)
            }
        }
        result.append(current.trimmingCharacters(in: .whitespaces))
        return result
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3600.0 + m * 60.0 + s
        } else if parts.count == 2 {
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60.0 + s
        }
        return nil
    }

    private static func stripMarkup(_ raw: String) -> String {
        var s = raw
        // Strip ASS override tags {\...}
        s = s.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        // Strip HTML/VTT tags <...>
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        // Collapse whitespace
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
