import Foundation

// Counts how many auto-named screenshots are sitting in the watched folder.
//
// The number exists so the Start button can say what it is about to do. Before
// this, the run pane showed an em dash until the first result came back, which
// gave no reason to press anything.
//
// The match rules mirror `sample_qwen.timestamp_from_name` exactly. If they
// drift, the app promises work the pipeline will not do — so the two spellings
// of the auto-save name, the Unicode normalization and the narrow-space
// substitution are all reproduced rather than approximated.
enum FolderScan {
    static let supportedExtensions: Set<String> =
        ["png", "jpg", "jpeg", "heic", "webp", "tif", "tiff"]

    private static let englishName = try! NSRegularExpression(
        pattern: #"^Screenshot \d{4}-\d{2}-\d{2} at \d{1,2}\.\d{2}\.\d{2}\s*(AM|PM)"#,
        options: [.caseInsensitive])
    private static let koreanName = try! NSRegularExpression(
        pattern: #"^스크린샷 \d{4}-\d{2}-\d{2} \d{6}"#)

    /// macOS writes a narrow no-break space before AM/PM in some locales, and
    /// Finder hands back decomposed Hangul. Both make a literal comparison miss.
    static func isAutoNamed(_ filename: String) -> Bool {
        let name = filename
            .precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\u{202f}", with: " ")
            .replacingOccurrences(of: "\u{00a0}", with: " ")
        let range = NSRange(name.startIndex..., in: name)
        return englishName.firstMatch(in: name, range: range) != nil
            || koreanName.firstMatch(in: name, range: range) != nil
    }

    struct Tally {
        /// Files in the folder still carrying an auto-save name.
        var candidates = 0
        /// Of those, the ones with no row in the review table yet.
        var pending = 0
        /// Every filename present, NFC-normalized. Lets the review screen tell
        /// which proposals still have a file to rename — a row whose original
        /// is gone was already applied, and counting it as pending work is how
        /// the confirm dialog came to promise 1,624 renames when the honest
        /// answer was zero.
        var presentNames: Set<String> = []
    }

    /// Top level only, matching the pipeline's own `root.iterdir()`.
    ///
    /// Pending is counted by *name membership*, not by subtracting row counts.
    /// Subtraction looks equivalent and is not: renaming removes files from the
    /// candidate set while their rows stay in the review table, so a folder with
    /// 503 candidates and 1,624 rows produced "1,624 of 503 analyzed" — a ratio
    /// above one, from two sets that only partly overlap.
    ///
    /// Called off the main actor: a folder on iCloud Drive can take a noticeable
    /// moment to list.
    static func tally(in folder: URL, analyzed: Set<String>) -> Tally {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return Tally()
        }
        var result = Tally()
        result.presentNames.reserveCapacity(names.count)
        for name in names {
            result.presentNames.insert(name.precomposedStringWithCanonicalMapping)
            let ext = (name as NSString).pathExtension.lowercased()
            guard supportedExtensions.contains(ext), isAutoNamed(name) else { continue }
            result.candidates += 1
            // Finder and Python disagree on Hangul composition often enough that
            // a raw string compare silently reports every Korean-named file as
            // unanalyzed.
            if !analyzed.contains(name.precomposedStringWithCanonicalMapping) {
                result.pending += 1
            }
        }
        return result
    }
}
