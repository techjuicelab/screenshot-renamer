import Foundation

// Editing a proposed name, and excluding a screenshot from the rename.
//
// The manifest is append-only and `latest_manifest_rows` keeps the *last* row
// per source, so an edit is expressed the same way the pipeline expresses a
// re-analysis: append a row. No sidecar file, no second source of truth, and
// `apply_renames.py` needs to know nothing about where the row came from.
//
// The one hazard is the `source` string. It is the dictionary key on the Python
// side, and macOS hands out Hangul filenames decomposed while almost everything
// else recomposes them. A path rebuilt from the review table can therefore look
// identical and hash differently — which would append a *new* entry instead of
// overriding, and end in two rows racing for one destination. So an override is
// only ever written against a source string read back out of the manifest.

struct ManifestOverride {
    var suggestedName: String
    var skip: Bool
}

struct ManifestIndex {
    /// NFC basename → the exact `source` string the manifest stores.
    var sourcePaths: [String: String] = [:]
    /// NFC basename → byte size recorded at analysis time, if any.
    var sourceSizes: [String: Int] = [:]
    /// NFC basename → the override in effect, if the last row is one.
    var overrides: [String: ManifestOverride] = [:]

    var isEmpty: Bool { sourcePaths.isEmpty }
}

enum ManifestStore {

    static func load(manifest: URL) -> ManifestIndex {
        guard let data = try? Data(contentsOf: manifest, options: .mappedIfSafe) else {
            return ManifestIndex()
        }
        var index = ManifestIndex()
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard
                let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let source = row["source"] as? String
            else { continue }
            let key = (source as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
            index.sourcePaths[key] = source
            if let size = (row["source_size"] as? NSNumber)?.intValue {
                index.sourceSizes[key] = size
            }
            // Last row wins, matching the Python. A later analysis row clears an
            // earlier override, which is the correct reading: re-analyzing a
            // screenshot supersedes what was typed for the previous proposal.
            if row["override"] as? Bool == true {
                index.overrides[key] = ManifestOverride(
                    suggestedName: row["suggested_name"] as? String ?? "",
                    skip: row["skip"] as? Bool ?? false)
            } else {
                index.overrides[key] = nil
            }
        }
        return index
    }

    enum WriteError: LocalizedError {
        case unknownSource(String)
        case unwritable(String)

        var errorDescription: String? {
            switch self {
            case .unknownSource(let name):
                return tr("\(name)의 원본 경로를 변경 예정표에서 찾지 못했습니다.",
                          "Could not find the manifest entry for \(name).")
            case .unwritable(let detail):
                return tr("변경 예정표에 쓰지 못했습니다: \(detail)",
                          "Could not write to the manifest: \(detail)")
            }
        }
    }

    /// Appends one override row. `suggestedName` is ignored when `skip` is set.
    static func write(
        originalName: String,
        suggestedName: String,
        skip: Bool,
        manifest: URL,
        index: ManifestIndex
    ) throws {
        let key = originalName.precomposedStringWithCanonicalMapping
        guard let source = index.sourcePaths[key] else {
            throw WriteError.unknownSource(originalName)
        }

        var row: [String: Any] = [
            "source": source,
            "suggested_name": suggestedName,
            "override": true,
            "overridden_at": ISO8601DateFormatter().string(from: Date()),
            // The row came from a person looking at the picture. Nothing about
            // it needs a second opinion.
            "review_required": false,
            "confidence": 1.0,
            "warnings": [],
        ]
        if skip {
            row["skip"] = true
        }
        // Carrying this forward keeps the "file changed since analysis" guard
        // alive for edited rows; dropping it would quietly disable the check.
        if let size = index.sourceSizes[key] {
            row["source_size"] = size
        }

        guard
            let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
            var line = String(data: data, encoding: .utf8)
        else {
            throw WriteError.unwritable("encode")
        }
        line.append("\n")

        do {
            let handle = try FileHandle(forWritingTo: manifest)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            throw WriteError.unwritable(error.localizedDescription)
        }
    }

    /// Normalizes what a person typed into something the pipeline will accept:
    /// no path separators, and the original extension preserved.
    static func sanitize(_ text: String, keepingExtensionOf original: String) -> String {
        var name = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        guard !name.isEmpty, name != ".", name != ".." else { return "" }

        let ext = (original as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return name }
        if (name as NSString).pathExtension.lowercased() != ext {
            name = "\(name).\(ext)"
        }
        return name
    }
}
