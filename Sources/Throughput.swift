import Foundation

// How long a screenshot actually takes, read back out of this folder's own
// manifest rather than guessed.
//
// The setting that decides this is the analysis resolution, and its effect is
// not subtle: measured over 1,624 screenshots, time tracks the *image* token
// count at r = 0.908 while the generated text — always about 95 tokens — tracks
// it at r = 0.047. The model spends its time reading, not writing. Halving the
// long edge quarters the pixels, and the wait falls with them.
//
// That is worth showing next to the picker. Without it the choice is "2000 or
// 1400?" with no way to answer; with it the choice is "15초 or 8초?".

struct Throughput {
    struct Bucket: Identifiable {
        /// Longest-edge cap the run used. `nil` means original resolution.
        var dimension: Int?
        var samples: Int
        var medianSeconds: Double
        var medianTokens: Double

        var id: Int { dimension ?? -1 }
    }

    var model: String
    var buckets: [Bucket]
    /// wall_seconds ≈ fixedSeconds + secondsPerToken * promptTokens
    var secondsPerToken: Double
    var fixedSeconds: Double

    /// The capped bucket with the most evidence behind it. Estimates for other
    /// resolutions are scaled from this one.
    var reference: Bucket? {
        buckets.filter { $0.dimension != nil }.max { $0.samples < $1.samples }
    }

    func measured(dimension: Int) -> Bucket? {
        buckets.first { $0.dimension == dimension && $0.samples >= 8 }
    }

    /// Seconds per screenshot at a resolution this folder has never run at.
    ///
    /// Image tokens scale with area, so a cap of `d` against a reference cap of
    /// `r` scales them by (d/r)². This is an upper bound on the difference:
    /// screenshots already smaller than the cap are untouched by either value,
    /// and they dilute the change.
    func estimatedSeconds(dimension: Int) -> Double? {
        guard let reference, let referenceDimension = reference.dimension,
              referenceDimension > 0, reference.medianTokens > 0
        else { return nil }
        let scale = pow(Double(dimension) / Double(referenceDimension), 2)
        let tokens = reference.medianTokens * scale
        return max(0.5, fixedSeconds + secondsPerToken * tokens)
    }

    /// What the picker should say for one option.
    func label(for dimension: Int) -> (seconds: Double, isMeasured: Bool)? {
        if let hit = measured(dimension: dimension) {
            return (hit.medianSeconds, true)
        }
        guard let estimate = estimatedSeconds(dimension: dimension) else { return nil }
        return (estimate, false)
    }
}

enum ThroughputLoader {
    /// Records the app keeps to compute from. A folder with a long history does
    /// not need all of it, and reading the tail keeps this cheap on a manifest
    /// that has grown to tens of megabytes.
    private static let maxBytes = 8 << 20
    private static let maxRecords = 4000

    /// Only single-attempt records are usable: `wall_seconds` on a retried row
    /// belongs to whichever attempt won, and the two attempts ran at different
    /// resolutions. Mixing them would attribute a full-resolution cost to the
    /// capped setting.
    static func load(manifest: URL, model: String) -> Throughput? {
        guard let handle = try? FileHandle(forReadingFrom: manifest) else { return nil }
        defer { try? handle.close() }

        let size = (try? handle.seekToEnd()).map(Int.init) ?? 0
        guard size > 0 else { return nil }
        try? handle.seek(toOffset: UInt64(max(0, size - maxBytes)))
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }

        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        // A tail read almost always starts mid-record.
        if size > maxBytes, !lines.isEmpty { lines.removeFirst() }
        if lines.count > maxRecords { lines.removeFirst(lines.count - maxRecords) }

        var samples: [(dimension: Int?, seconds: Double, tokens: Double)] = []
        for line in lines {
            guard
                let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                (row["model"] as? String) == model,
                (row["attempt_count"] as? NSNumber)?.intValue ?? 1 == 1,
                let seconds = (row["wall_seconds"] as? NSNumber)?.doubleValue, seconds > 0,
                let metrics = row["metrics"] as? [String: Any],
                let tokens = (metrics["prompt_tokens"] as? NSNumber)?.doubleValue, tokens > 0
            else { continue }
            samples.append((
                dimension: (row["analysis_max_dimension"] as? NSNumber)?.intValue,
                seconds: seconds,
                tokens: tokens))
        }
        guard samples.count >= 8 else { return nil }

        var buckets: [Throughput.Bucket] = []
        for dimension in Set(samples.map(\.dimension)) {
            let group = samples.filter { $0.dimension == dimension }
            guard group.count >= 4 else { continue }
            buckets.append(.init(
                dimension: dimension,
                samples: group.count,
                medianSeconds: median(group.map(\.seconds)),
                medianTokens: median(group.map(\.tokens))))
        }
        guard !buckets.isEmpty else { return nil }

        let (slope, intercept) = fit(x: samples.map(\.tokens), y: samples.map(\.seconds))
        return Throughput(
            model: model,
            buckets: buckets.sorted { ($0.dimension ?? .max) < ($1.dimension ?? .max) },
            // A negative slope would mean bigger images run faster; that is
            // noise from a thin sample, not a finding, and it would make every
            // estimate lie in the reassuring direction.
            secondsPerToken: max(0, slope),
            fixedSeconds: max(0, intercept))
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }

    private static func fit(x: [Double], y: [Double]) -> (slope: Double, intercept: Double) {
        let n = Double(x.count)
        guard n > 1 else { return (0, y.first ?? 0) }
        let meanX = x.reduce(0, +) / n
        let meanY = y.reduce(0, +) / n
        let numerator = zip(x, y).reduce(0) { $0 + ($1.0 - meanX) * ($1.1 - meanY) }
        let denominator = x.reduce(0) { $0 + pow($1 - meanX, 2) }
        guard denominator > 0 else { return (0, meanY) }
        let slope = numerator / denominator
        return (slope, meanY - slope * meanX)
    }
}
