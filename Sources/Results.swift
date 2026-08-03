import Foundation

// Reads the review table that bulk_dry_run.py writes (csv.DictWriter, utf-8-sig).
// Fields, in order: 원본파일 변경후파일 신뢰도 검토필요 분류 개인정보종류 분석근거 경고 분석횟수 처리초 오류

struct ReviewRow: Identifiable, Hashable {
    var original: String
    var proposed: String
    var confidence: Double?
    var needsReview: Bool
    var category: String
    var privacy: String
    var rationale: String
    var warnings: String
    var error: String

    var id: String { original }
    var hasError: Bool { !error.isEmpty }

    var statusLabel: String {
        if hasError { return tr("오류", "Error") }
        return needsReview ? tr("검토", "Check") : tr("통과", "Pass")
    }
}

enum ReviewTable {
    static func load(_ url: URL) -> [ReviewRow] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        // utf-8-sig — strip the BOM or the first header cell never matches.
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        guard let text = String(data: bytes, encoding: .utf8) else { return [] }

        let records = parseCSV(text)
        guard let header = records.first else { return [] }
        // Not Dictionary(uniqueKeysWithValues:) — that traps on a duplicate
        // column, which turns a malformed CSV into a crash instead of an empty
        // table. First occurrence wins.
        var index: [String: Int] = [:]
        for (offset, name) in header.enumerated() where index[name] == nil {
            index[name] = offset
        }
        func field(_ row: [String], _ name: String) -> String {
            guard let i = index[name], i < row.count else { return "" }
            return row[i]
        }

        return records.dropFirst().compactMap { row in
            let original = field(row, "원본파일")
            guard !original.isEmpty else { return nil }
            return ReviewRow(
                original: original,
                proposed: field(row, "변경후파일"),
                confidence: Double(field(row, "신뢰도")),
                needsReview: field(row, "검토필요") == "예",
                category: field(row, "분류"),
                privacy: field(row, "개인정보종류"),
                rationale: field(row, "분석근거"),
                warnings: field(row, "경고"),
                error: field(row, "오류")
            )
        }
    }

    /// RFC4180-style parse. Rationale text contains commas and quotes, and a
    /// naive split on "," corrupts every row that has them.
    private static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false

        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count, chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                        continue
                    }
                    inQuotes = false
                } else {
                    field.append(c)
                }
            } else if c == "\"" {
                inQuotes = true
            } else if c == "," {
                row.append(field)
                field = ""
            } else if c.isNewline {
                // Must be isNewline, not `c == "\r" || c == "\n"`.
                // Python's csv writer emits CRLF, and Swift folds "\r\n" into a
                // SINGLE Character (one grapheme cluster) that equals neither
                // "\r" nor "\n". Comparing against them individually made every
                // row merge into one 16,251-field header — and that duplicate
                // header crashed the app on launch.
                row.append(field)
                rows.append(row)
                row = []
                field = ""
            } else {
                field.append(c)
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    /// Cheap progress probe that works even when the app did not start the run
    /// (for example the other Mac is running it and iCloud is syncing the file).
    static func manifestCount(_ url: URL) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        var count = 0
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            count += chunk.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        }
        return count
    }
}
