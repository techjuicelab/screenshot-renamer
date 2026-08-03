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
    /// NFC basename → the override in effect, if the last row is one.
    var overrides: [String: ManifestOverride] = [:]
}

enum ManifestStore {

    private static func key(forSource source: String) -> String {
        (source as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
    }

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
            // Last row wins, matching the Python. A later analysis row clears an
            // earlier override, which is the correct reading: re-analyzing a
            // screenshot supersedes what was typed for the previous proposal.
            if row["override"] as? Bool == true {
                index.overrides[key(forSource: source)] = ManifestOverride(
                    suggestedName: row["suggested_name"] as? String ?? "",
                    skip: row["skip"] as? Bool ?? false)
            } else {
                index.overrides[key(forSource: source)] = nil
            }
        }
        return index
    }

    /// The last complete row recorded for a screenshot, whatever wrote it.
    private static func lastRow(forOriginal name: String, manifest: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: manifest, options: .mappedIfSafe) else { return nil }
        let wanted = name.precomposedStringWithCanonicalMapping
        var found: [String: Any]?
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard
                let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let source = row["source"] as? String,
                key(forSource: source) == wanted
            else { continue }
            found = row
        }
        return found
    }

    enum WriteError: LocalizedError {
        case unknownSource(String)
        case unwritable(String)
        case emptyName(String)
        case tooLong(String, Int)

        var errorDescription: String? {
            switch self {
            case .unknownSource(let name):
                return tr("\(name)의 원본 경로를 변경 예정표에서 찾지 못했습니다.",
                          "Could not find the manifest entry for \(name).")
            case .unwritable(let detail):
                return tr("변경 예정표에 쓰지 못했습니다: \(detail)",
                          "Could not write to the manifest: \(detail)")
            case .emptyName(let name):
                return tr("\(name)의 이름이 비어 있어 저장하지 않았습니다.",
                          "Refused to save an empty name for \(name).")
            case .tooLong(let name, let bytes):
                return tr("이름이 너무 깁니다 (\(bytes)/\(maxNameBytes)바이트). 더 짧게 지어 주세요: \(name)",
                          "That name is too long (\(bytes)/\(maxNameBytes) bytes). Try a shorter one: \(name)")
            }
        }
    }

    /// macOS stores filenames decomposed and caps them at 255 bytes in that
    /// form, which `apply_renames.py` checks too. A single over-long name is
    /// not a local problem there: `build_entries` collects it as a *problem*
    /// and raises, so one hand-typed Korean name can block the whole batch.
    /// Catching it at the keyboard beats failing at apply time.
    static let maxNameBytes = 255

    static func nameBytes(_ name: String) -> Int {
        name.decomposedStringWithCanonicalMapping.utf8.count
    }

    /// Appends one override row, built by copying the screenshot's last row and
    /// changing only what the person changed.
    ///
    /// Copying rather than composing a fresh row is the whole correctness story.
    /// A hand-built row lacked `pipeline_version`, which made
    /// `reusable_completed_result` fall through to the oldest reuse rules and
    /// decide the screenshot was not finished — so the next run re-analyzed it
    /// and appended a fresh analysis *after* the override, silently discarding
    /// the name the user had typed. Inheriting the row keeps the version, the
    /// rationale, the metrics and the size guard intact.
    static func write(
        originalName: String,
        suggestedName: String,
        skip: Bool,
        manifest: URL
    ) throws {
        guard var row = lastRow(forOriginal: originalName, manifest: manifest) else {
            throw WriteError.unknownSource(originalName)
        }

        // Excluding keeps the name. Blanking it would fail the same reuse check
        // in the other direction — an empty `suggested_name` reads as "never
        // finished", and the screenshot would be re-analyzed on every run.
        //
        // Enforced rather than documented: the comment above was already here
        // when a caller passed "" for an exclusion and silently un-excluded the
        // file. An invariant only one side honours is not an invariant.
        guard !suggestedName.isEmpty else {
            throw WriteError.emptyName(originalName)
        }
        let bytes = nameBytes(suggestedName)
        guard bytes <= maxNameBytes else {
            throw WriteError.tooLong(suggestedName, bytes)
        }
        row["suggested_name"] = suggestedName
        row["skip"] = skip
        row["override"] = true
        row["overridden_at"] = ISO8601DateFormatter().string(from: Date())
        // A person looked at the picture and decided. Nothing here needs a
        // second opinion, and no warning survives the decision.
        row["review_required"] = false
        row["warnings"] = []
        row["summary"] = summary(from: suggestedName)
        // An edited name supersedes whatever went wrong during analysis.
        row["error"] = nil
        row.removeValue(forKey: "error")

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

    /// The descriptive middle of a filename: `20260724-223556_설명.png` → `설명`.
    /// The review table and the pipeline's own reuse checks both read this
    /// field, so an override that changed only `suggested_name` would leave the
    /// two disagreeing about what the screenshot is.
    private static func summary(from suggestedName: String) -> String {
        let stem = (suggestedName as NSString).deletingPathExtension
        guard let underscore = stem.firstIndex(of: "_") else { return stem }
        return String(stem[stem.index(after: underscore)...])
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
