import Foundation

// Everything that must survive moving to a different Mac lives in the watched
// folder itself, not in UserDefaults. Put that folder in iCloud Drive, install
// the app on a second Mac, and the folder brings the settings and the analysis
// history with it.
//
// Model choice is stored PER HOST: a 16 GB MacBook and a 32 GB desktop should
// not be forced onto the same model.

struct AppConfig: Codable {
    struct HostSettings: Codable {
        var model: String?
        var maxDimension: Int?
    }

    var schemaVersion: Int = 1
    /// Used when this host has no entry yet and nothing better can be inferred.
    /// `ModelCatalog.suggestedDefault` normally decides first, using the real
    /// memory of the machine and what is already installed.
    var defaultModel: String = "qwen3-vl:4b"
    var defaultMaxDimension: Int = 2000
    var hosts: [String: HostSettings] = [:]
    /// Extra tags the user typed in by hand, so a model released after this
    /// build still shows up in the picker on every machine.
    var customModels: [String] = []

    static let fileName = "app-config.json"
}

enum Machine {
    /// `.local` suffix and case vary; normalize so the same Mac always maps to
    /// the same config key.
    static var hostKey: String {
        var name = ProcessInfo.processInfo.hostName
        if name.hasSuffix(".local") { name.removeLast(6) }
        return name.isEmpty ? "unknown-host" : name
    }

    static var displayName: String { hostKey }

    static var memoryGB: Double {
        Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    }
}

@MainActor
final class ConfigStore: ObservableObject {
    @Published var folder: URL
    @Published var config: AppConfig

    /// Where all state lives: manifests, the review table, the log, this config.
    var workDir: URL { folder.appendingPathComponent(".screenshot-renamer", isDirectory: true) }
    private var configURL: URL { workDir.appendingPathComponent(AppConfig.fileName) }

    private static let folderDefaultsKey = "watchedFolderPath"

    /// Wherever this Mac actually drops screenshots. macOS keeps that in
    /// `com.apple.screencapture location`; it is unset until the user changes it
    /// from the default, which is the Desktop.
    static var defaultFolder: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard
            let raw = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"),
            !raw.isEmpty
        else { return home.appendingPathComponent("Desktop", isDirectory: true) }

        let expanded = (raw as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return home.appendingPathComponent("Desktop", isDirectory: true) }
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }

    init() {
        // The folder path itself is the one thing that cannot live inside the
        // folder. It is per-machine anyway — iCloud Drive resolves to a
        // different absolute path under a different short user name.
        let saved = UserDefaults.standard.string(forKey: Self.folderDefaultsKey)
        folder = saved.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultFolder
        config = AppConfig()
        load()
    }

    func setFolder(_ url: URL) {
        folder = url
        UserDefaults.standard.set(url.path, forKey: Self.folderDefaultsKey)
        ensureWorkDir()
        load()
    }

    func load() {
        guard
            let data = try? Data(contentsOf: configURL),
            let decoded = try? JSONDecoder().decode(AppConfig.self, from: data)
        else { return }
        config = decoded
    }

    func save() {
        guard FileManager.default.fileExists(atPath: workDir.path) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config) else { return }
        try? data.write(to: configURL, options: .atomic)
    }

    /// Created only on a deliberate act — picking a folder, or starting a run —
    /// so the app never leaves a state directory in a folder the user merely
    /// browsed to and changed their mind about. On first launch the watched
    /// folder is a guess, and a guess should not write anything.
    func ensureWorkDir() {
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    // MARK: - Per-host settings

    var selectedModel: String {
        get { config.hosts[Machine.hostKey]?.model ?? config.defaultModel }
        set {
            var host = config.hosts[Machine.hostKey] ?? .init()
            host.model = newValue
            config.hosts[Machine.hostKey] = host
            save()
        }
    }

    var maxDimension: Int {
        get { config.hosts[Machine.hostKey]?.maxDimension ?? config.defaultMaxDimension }
        set {
            var host = config.hosts[Machine.hostKey] ?? .init()
            host.maxDimension = newValue
            config.hosts[Machine.hostKey] = host
            save()
        }
    }

    func addCustomModel(_ tag: String) {
        let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !config.customModels.contains(clean) else { return }
        config.customModels.append(clean)
        save()
    }

    func removeCustomModel(_ tag: String) {
        config.customModels.removeAll { $0 == tag }
        save()
    }

    // MARK: - Layout

    /// Manifests are per model so switching models never mixes two models'
    /// proposals in one file.
    ///
    /// An existing manifest for the same model is adopted under whatever name it
    /// already has. Earlier versions of this pipeline dated the filename
    /// (`dry-run-20260722-qwen3.5-9b.jsonl`), and a folder carried over from one
    /// of those holds every completed analysis in it — insisting on the current
    /// name would silently re-analyze all of them.
    func manifestURL(for model: String) -> URL {
        let canonical = workDir.appendingPathComponent("dry-run-\(Self.slug(model)).jsonl")
        if FileManager.default.fileExists(atPath: canonical.path) { return canonical }
        if let adopted = existingManifest(for: model) { return adopted }
        return canonical
    }

    /// Newest `dry-run-*<slug>.jsonl` in the work directory, if any. The suffix
    /// must match exactly so `qwen3.5:9b` never adopts `qwen3.5:9b-q8_0`'s file.
    private func existingManifest(for model: String) -> URL? {
        let slug = Self.slug(model)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: workDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter {
                $0.pathExtension == "jsonl"
                    && $0.lastPathComponent.hasPrefix("dry-run-")
                    && $0.deletingPathExtension().lastPathComponent.hasSuffix(slug)
            }
            .max {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
    }

    func reviewCSVURL(for model: String) -> URL {
        manifestURL(for: model).deletingPathExtension().appendingPathExtension("csv")
    }

    var logURL: URL { workDir.appendingPathComponent("screenshot-renamer.log") }

    static func slug(_ model: String) -> String {
        model
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
    }

    // MARK: - Pipeline

    /// The app drives a Python pipeline instead of reimplementing the analysis
    /// in Swift. A copy ships inside the app bundle, so a fresh install works
    /// against any folder — but a copy sitting in the watched folder wins, which
    /// is what lets someone edit the prompt or the naming rules for their own
    /// library without rebuilding the app.
    static let scriptNames = ["bulk_dry_run.py", "apply_renames.py", "sample_qwen.py"]

    static var bundledPipeline: URL? {
        let url = Bundle.main.resourceURL?.appendingPathComponent("pipeline", isDirectory: true)
        guard let url, hasScripts(url) else { return nil }
        return url
    }

    private static func hasScripts(_ directory: URL) -> Bool {
        scriptNames.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    var pipelineDir: URL? {
        Self.hasScripts(workDir) ? workDir : Self.bundledPipeline
    }

    /// True when the pipeline in use is the user's own copy rather than the one
    /// inside the app bundle. Worth surfacing: it explains why a change to the
    /// bundled scripts had no effect.
    var usesFolderPipeline: Bool { Self.hasScripts(workDir) }

    var pipelineIsPresent: Bool { pipelineDir != nil }

    func script(_ name: String) -> URL? {
        pipelineDir?.appendingPathComponent(name)
    }
}
