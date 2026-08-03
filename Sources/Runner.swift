import Foundation

// Drives the existing Python pipeline. The pipeline already survived 1,624
// images with resume, locking and rollback journals, so the app deliberately
// wraps it rather than reimplementing any of it in Swift.
//
// Parsed stdout contract (bulk_dry_run.py):
//   대상 N개 / 완료 M개 / 남음 K개
//   [i/n] 분석 시작: NAME
//   [i/n] 통과|검토|오류 NAME -> SUGGESTED | 12.3초 | ETA 0.42시간
//   완료: PATH
// Exit codes: 0 = done, 2 = finished with item errors, 130 = user stopped.

struct RunProgress {
    var done: Int = 0
    var total: Int = 0
    var current: String = ""
    var lastResult: String = ""
    var etaHours: Double?
    var passed: Int = 0
    var review: Int = 0
    var errors: Int = 0

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, Double(done) / Double(total))
    }
}

/// A best-effort cross-machine advisory lease.
///
/// The Python side takes a real `flock`, but flock is local to one kernel — it
/// cannot stop a second Mac from starting a run on the same iCloud folder while
/// the first is mid-run. This lease is written into the shared folder and
/// refreshed while a run is alive.
///
/// It is NOT a distributed lock: iCloud propagation is not instant, so two Macs
/// starting within the same few seconds can both win. It closes the realistic
/// case (a run left going on the other Mac), and the UI says so plainly.
struct RunClaim: Codable {
    var host: String
    var pid: Int32
    var model: String
    var updatedAt: Date

    static let staleAfter: TimeInterval = 150

    var isStale: Bool { Date().timeIntervalSince(updatedAt) > Self.staleAfter }
    var isThisMachine: Bool { host == Machine.hostKey }
}

@MainActor
final class PipelineRunner: ObservableObject {
    enum State: Equatable {
        case idle
        case running
        case stopping
        case finished(String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress = RunProgress()
    @Published private(set) var tail: [String] = []
    /// Total lines ever seen. `tail.count` stops changing once it hits its cap,
    /// which is precisely when a long run needs the log view to keep scrolling.
    @Published private(set) var lineCounter = 0
    @Published var foreignClaim: RunClaim?

    private var process: Process?
    private var claimTimer: Timer?
    private var claimURL: URL?

    var isRunning: Bool { state == .running || state == .stopping }

    // MARK: - Claims

    static func claimURL(forManifest manifest: URL) -> URL {
        manifest.deletingPathExtension().appendingPathExtension("claim.json")
    }

    /// Returns another live machine's claim, if one exists.
    /// Encoder and decoder have to agree on dates. They did not: the claim was
    /// written with `.iso8601` and read with the default strategy, so every
    /// decode failed and the cross-Mac "already running" warning could never
    /// appear. One factory now, so the pair cannot drift again.
    private static func claimCoder() -> (JSONEncoder, JSONDecoder) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (encoder, decoder)
    }

    static func readForeignClaim(manifest: URL) -> RunClaim? {
        let url = claimURL(forManifest: manifest)
        guard
            let data = try? Data(contentsOf: url),
            let claim = try? claimCoder().1.decode(RunClaim.self, from: data)
        else { return nil }
        if claim.isStale || claim.isThisMachine { return nil }
        return claim
    }

    private func writeClaim(model: String) {
        guard let claimURL else { return }
        let claim = RunClaim(
            host: Machine.hostKey,
            pid: process?.processIdentifier ?? ProcessInfo.processInfo.processIdentifier,
            model: model,
            updatedAt: Date()
        )
        if let data = try? Self.claimCoder().0.encode(claim) {
            try? data.write(to: claimURL, options: .atomic)
        }
    }

    private func clearClaim() {
        claimTimer?.invalidate()
        claimTimer = nil
        if let claimURL { try? FileManager.default.removeItem(at: claimURL) }
        claimURL = nil
    }

    // MARK: - Run

    func start(config: ConfigStore, model: String) {
        guard !isRunning else { return }
        guard let entryScript = config.script("bulk_dry_run.py") else {
            state = .failed(tr("분석 스크립트를 찾을 수 없습니다.",
                               "Could not find the analysis script."))
            return
        }
        config.ensureWorkDir()

        let manifest = config.manifestURL(for: model)
        claimURL = Self.claimURL(forManifest: manifest)
        progress = RunProgress()
        tail = []
        state = .running

        let task = Process()
        // caffeinate keeps the Mac awake for the whole batch; -i idle, -m disk,
        // -s system. Wrapping python3 means the sleep block dies with the run.
        task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        task.arguments = [
            "-ims", "/usr/bin/python3", entryScript.path,
            "--root", config.folder.path,
            "--model", model,
            "--max-dimension", String(config.maxDimension),
            "--jsonl", manifest.path,
            "--csv", config.reviewCSVURL(for: model).path,
            "--log", config.logURL.path,
        ]
        task.currentDirectoryURL = config.folder

        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        task.environment = env

        let out = Pipe()
        let err = Pipe()
        task.standardOutput = out
        task.standardError = err

        let consume: @Sendable (FileHandle) -> Void = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in self?.ingest(text) }
        }
        out.fileHandleForReading.readabilityHandler = consume
        err.fileHandleForReading.readabilityHandler = consume

        task.terminationHandler = { [weak self] finished in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in self?.finish(code: finished.terminationStatus) }
        }

        do {
            try task.run()
            process = task
            writeClaim(model: model)
            claimTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.writeClaim(model: model) }
            }
        } catch {
            state = .failed(tr("실행하지 못했습니다: \(error.localizedDescription)",
                               "Could not start: \(error.localizedDescription)"))
            clearClaim()
        }
    }

    func stop() {
        guard let process, process.isRunning else { return }
        state = .stopping
        // SIGINT, not SIGTERM: bulk_dry_run.py maps KeyboardInterrupt to a clean
        // exit 130 that keeps the manifest resumable.
        kill(process.processIdentifier, SIGINT)
    }

    private func finish(code: Int32) {
        process = nil
        clearClaim()
        switch code {
        case 0:
            state = .finished(tr("완료했습니다. 검토표를 확인하세요.",
                                 "Done. Take a look at the review list."))
        case 2:
            state = .finished(tr(
                "완료했지만 \(progress.errors)개 항목에서 오류가 있었습니다. 다시 실행하면 그 항목만 재시도합니다.",
                "Finished with errors on \(progress.errors) items. Running again retries only those."))
        case 130:
            state = .finished(tr("중단했습니다. 다시 시작하면 이어서 진행합니다.",
                                 "Stopped. Starting again picks up where it left off."))
        default:
            state = .failed(tr("비정상 종료 (코드 \(code)). 로그를 확인하세요.",
                               "Exited abnormally (code \(code)). Check the log."))
        }
    }

    // MARK: - Output parsing

    private static let headerRE = try! NSRegularExpression(
        pattern: #"대상 (\d+)개 / 완료 (\d+)개 / 남음 (\d+)개"#)
    private static let startRE = try! NSRegularExpression(
        pattern: #"^\[(\d+)/(\d+)\] 분석 시작: (.+)$"#)
    private static let doneRE = try! NSRegularExpression(
        pattern: #"^\[(\d+)/(\d+)\] (통과|검토|오류) (.+?) -> (.*?) \| ([\d.]+)초 \| ETA ([\d.]+)시간$"#)

    private func ingest(_ chunk: String) {
        for line in chunk.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = String(line)
            tail.append(text)
            lineCounter += 1
            if tail.count > 400 { tail.removeFirst(tail.count - 400) }
            parse(text)
        }
    }

    private func parse(_ line: String) {
        let range = NSRange(line.startIndex..., in: line)

        if let m = Self.headerRE.firstMatch(in: line, range: range) {
            progress.total = Int(line[Range(m.range(at: 3), in: line)!]) ?? 0
            return
        }
        if let m = Self.startRE.firstMatch(in: line, range: range) {
            progress.total = Int(line[Range(m.range(at: 2), in: line)!]) ?? progress.total
            progress.current = String(line[Range(m.range(at: 3), in: line)!])
            return
        }
        if let m = Self.doneRE.firstMatch(in: line, range: range) {
            progress.done = Int(line[Range(m.range(at: 1), in: line)!]) ?? progress.done
            progress.total = Int(line[Range(m.range(at: 2), in: line)!]) ?? progress.total
            switch String(line[Range(m.range(at: 3), in: line)!]) {
            case "통과": progress.passed += 1
            case "검토": progress.review += 1
            default: progress.errors += 1
            }
            progress.lastResult = String(line[Range(m.range(at: 5), in: line)!])
            progress.etaHours = Double(line[Range(m.range(at: 7), in: line)!])
            progress.current = ""
        }
    }
}

// MARK: - Apply / rollback

enum ApplyResult {
    case success(String)
    case failure(String)
}

@MainActor
enum RenameActions {
    /// Runs apply_renames.py. Without `execute` this is `--dry-run`, which
    /// performs every check the real run performs and then stops.
    static func apply(config: ConfigStore, model: String, execute: Bool) async -> ApplyResult {
        guard let script = config.script("apply_renames.py") else { return .failure(missingScript) }
        config.ensureWorkDir()
        let args = [
            script.path, "apply",
            "--root", config.folder.path,
            "--manifest", config.manifestURL(for: model).path,
            "--journal-dir", config.workDir.path,
            execute ? "--execute" : "--dry-run",
        ]
        return await run(python: args, cwd: config.folder)
    }

    static func rollback(config: ConfigStore, journal: URL, execute: Bool) async -> ApplyResult {
        guard let script = config.script("apply_renames.py") else { return .failure(missingScript) }
        var args = [
            script.path, "rollback",
            "--journal", journal.path,
        ]
        if execute { args.append("--execute") }
        return await run(python: args, cwd: config.folder)
    }

    private static var missingScript: String {
        tr("이름 변경 스크립트를 찾을 수 없습니다.", "Could not find the rename script.")
    }

    /// The journal a rollback would use, with the time it was written.
    ///
    /// The timestamp is half the value: "roll back" is only a safe-feeling
    /// button when the UI can say *what* it rolls back to.
    static func latestJournal(in workDir: URL) -> (url: URL, date: Date)? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: workDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("rename-rollback-") && $0.pathExtension == "json" }
            .map { url in
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                return (url: url, date: date)
            }
            .max { $0.date < $1.date }
    }

    /// Runs off the main actor on purpose. Applying ~1,600 renames takes long
    /// enough that doing the blocking read on the main thread freezes the window.
    private static func run(python args: [String], cwd: URL) async -> ApplyResult {
        let cwdPath = cwd.path
        return await Task.detached(priority: .userInitiated) { () -> ApplyResult in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            task.arguments = args
            task.currentDirectoryURL = URL(fileURLWithPath: cwdPath, isDirectory: true)
            var env = ProcessInfo.processInfo.environment
            env["PYTHONUNBUFFERED"] = "1"
            env["PYTHONIOENCODING"] = "utf-8"
            task.environment = env

            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe
            do {
                try task.run()
            } catch {
                return .failure(tr("실행하지 못했습니다: \(error.localizedDescription)",
                                   "Could not start: \(error.localizedDescription)"))
            }
            // Read before waiting: a large report can exceed the pipe buffer and
            // wedge the child if we wait for exit first.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let text = String(data: data, encoding: .utf8) ?? ""
            guard task.terminationStatus == 0 else {
                return .failure(text.isEmpty
                    ? tr("코드 \(task.terminationStatus)로 종료했습니다.",
                         "Exited with code \(task.terminationStatus).")
                    : text)
            }
            return .success(text)
        }.value
    }
}
