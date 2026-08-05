import AppKit
import Combine
import SwiftUI

// Sparkle is embedded by build.sh. Guarded so that a build without it — no
// network on a first build, or an explicitly stripped-down one — still
// compiles, just without update checking.
#if canImport(Sparkle)
import Sparkle
#endif

@MainActor
final class AppState: ObservableObject {
    let config = ConfigStore()
    let runner = PipelineRunner()
    private let ollama = OllamaClient()

    #if canImport(Sparkle)
    /// `AppState` is created once, at launch, and lives as long as the app, so
    /// it is the natural owner of the updater. Started eagerly rather than
    /// lazily: the scheduled background check only runs while the updater is
    /// alive, and nothing else would ever construct it.
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    #endif

    @Published var pane: Pane = .run
    @Published var ollamaReachable = true
    @Published var installed: [OllamaModel] = []
    @Published var rows: [ReviewRow] = []
    @Published var pullingTag: String?
    @Published var pullStatus: String = ""
    @Published var pullFraction: Double?
    @Published var banner: Banner?
    @Published var foreignClaim: RunClaim?
    /// Files in the folder still carrying an auto-save name, and how many of
    /// those the current model has no proposal for yet.
    @Published var candidateCount = 0
    @Published var pendingCount = 0
    /// Every filename currently in the folder, NFC-normalized.
    @Published var presentNames: Set<String> = []
    @Published var latestJournal: (url: URL, date: Date)?
    /// Measured pace for the selected model, read back out of its manifest.
    @Published var throughput: Throughput?
    /// Source paths and review-screen edits, also from the manifest.
    @Published var manifestIndex = ManifestIndex()
    private var manifestStamp: String?

    /// Publishing the language here — rather than from a separate store — is
    /// what makes a switch redraw every pane: they all observe `AppState`.
    @Published var language: Language = LanguagePreference.load() {
        didSet {
            activeLanguage = language.resolved
            LanguagePreference.save(language)
        }
    }

    struct Banner: Identifiable {
        let id = UUID()
        var text: String
        var isError: Bool
    }

    private var pullTask: Task<Void, Never>?
    private var pollTimer: Timer?
    private var forwarded: [AnyCancellable] = []

    /// Views observe `AppState` and reach through it for `config` and `runner`,
    /// so those two have to republish here or their changes never reach a body.
    /// Without this the progress card sat frozen through an entire run: the
    /// numbers were updating on `runner`, and nothing was listening.
    init() {
        forwarded = [config.objectWillChange, runner.objectWillChange].map { publisher in
            publisher.sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }

    var memoryGB: Double { Machine.memoryGB }

    var installedVision: [OllamaModel] { installed.filter(\.isVision) }

    func isInstalled(_ tag: String) -> Bool {
        installed.contains { $0.name == tag }
    }

    /// Catalog plus anything installed plus anything hand-added, deduped.
    var pickerTags: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for tag in ModelCatalog.all.map(\.tag) + installedVision.map(\.name) + config.config.customModels
        where seen.insert(tag).inserted {
            out.append(tag)
        }
        return out
    }

    // MARK: - Derived counts

    /// Counted over rows still awaiting a decision. A badge that keeps showing
    /// 202 for a batch renamed months ago is asking for attention it does not
    /// need.
    var reviewCount: Int { openRows.filter { $0.needsReview && !isSkipped($0) }.count }
    var errorCount: Int { openRows.filter(\.hasError).count }
    var analyzedCount: Int { rows.count }

    /// Candidates that already have a proposal. The complement of `pendingCount`
    /// within the folder — deliberately not `rows.count`, which also counts rows
    /// for files that have since been renamed and are no longer candidates.
    var analyzedCandidateCount: Int { max(0, candidateCount - pendingCount) }

    var canStart: Bool {
        config.pipelineIsPresent && ollamaReachable && !runner.isRunning
    }

    // MARK: - Lifecycle

    func bootstrap() {
        activeLanguage = language.resolved
        Task {
            // Refresh first: the default should know what is already on disk,
            // otherwise a fresh Mac is told to download a model it has.
            await refresh()
            if config.config.hosts[Machine.hostKey]?.model == nil {
                config.selectedModel = ModelCatalog.suggestedDefault(
                    memoryGB: memoryGB, installed: installedVision.map(\.name))
                reloadRows()
            }
        }
        // `.task` can run more than once for one window; without this each pass
        // left another live timer behind, each firing its own refresh.
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.runner.isRunning else { return }
                await self.refresh()
            }
        }
    }

    func refresh() async {
        ollamaReachable = await ollama.isReachable()
        if ollamaReachable {
            installed = (try? await ollama.listModels()) ?? []
        }
        reloadRows()
        foreignClaim = PipelineRunner.readForeignClaim(
            manifest: config.manifestURL(for: config.selectedModel))
        latestJournal = RenameActions.latestJournal(in: config.workDir)
        await rescanFolder()
        await reloadManifest()
    }

    /// Re-parsed only when the manifest actually changed. The refresh timer
    /// fires every 20 seconds and this reads megabytes.
    func reloadManifest(force: Bool = false) async {
        let model = config.selectedModel
        let manifest = config.manifestURL(for: model)
        let attributes = try? FileManager.default.attributesOfItem(atPath: manifest.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let stamp = "\(model)|\(size)|\(modified)"
        guard force || stamp != manifestStamp else { return }
        manifestStamp = stamp

        let loaded = await Task.detached(priority: .utility) {
            (throughput: ThroughputLoader.load(manifest: manifest, model: model),
             index: ManifestStore.load(manifest: manifest))
        }.value
        throughput = loaded.throughput
        manifestIndex = loaded.index
    }

    // MARK: - Review edits

    func override(for originalName: String) -> ManifestOverride? {
        manifestIndex.overrides[originalName.precomposedStringWithCanonicalMapping]
    }

    /// The name that would actually be applied to this row.
    func effectiveName(for row: ReviewRow) -> String {
        override(for: row.original)?.suggestedName.isEmpty == false
            ? override(for: row.original)!.suggestedName
            : row.proposed
    }

    func isSkipped(_ row: ReviewRow) -> Bool {
        override(for: row.original)?.skip ?? false
    }

    var skippedCount: Int { rows.filter { isSkipped($0) } .count }
    var editedCount: Int {
        rows.filter { row in
            guard let hit = override(for: row.original), !hit.skip else { return false }
            return hit.suggestedName != row.proposed
        }.count
    }

    /// Rows that `이름 바꾸기` would actually touch.
    var applicableCount: Int { rows.filter { isApplicable($0) }.count }

    func editProposal(_ row: ReviewRow, to name: String) {
        let cleaned = ManifestStore.sanitize(name, keepingExtensionOf: row.original)
        guard !cleaned.isEmpty else {
            show(tr("이름이 비어 있습니다.", "The name is empty."), isError: true)
            return
        }
        guard cleaned != effectiveName(for: row) else { return }
        writeOverride(row, name: cleaned, skip: false)
    }

    /// Excluding carries the name forward. Blanking it looks harmless and is
    /// not: an empty `suggested_name` fails the pipeline's reuse check, the
    /// screenshot is re-analyzed, and the fresh analysis row lands *after* the
    /// override — dropping the `skip` flag and renaming the one file the user
    /// explicitly took out of the batch. `Manifest.write` says exactly this;
    /// this call site used to ignore it.
    func setSkipped(_ row: ReviewRow, _ skip: Bool) {
        writeOverride(row, name: effectiveName(for: row), skip: skip)
    }

    /// Restores whatever the model last proposed, by writing the analysis name
    /// back as an override. Rewinding the manifest is not an option — it is
    /// append-only, and rewriting it would race the pipeline.
    func resetOverride(_ row: ReviewRow) {
        writeOverride(row, name: row.proposed, skip: false)
    }

    private func writeOverride(_ row: ReviewRow, name: String, skip: Bool) {
        let manifest = config.manifestURL(for: config.selectedModel)
        do {
            try ManifestStore.write(
                originalName: row.original, suggestedName: name, skip: skip,
                manifest: manifest)
            Task { await reloadManifest(force: true) }
        } catch {
            show(error.localizedDescription, isError: true)
        }
    }

    /// Wall-clock estimate for everything still waiting, at a given resolution.
    func projectedSeconds(dimension: Int) -> Double? {
        guard pendingCount > 0, let pace = throughput?.label(for: dimension)?.seconds else {
            return nil
        }
        return pace * Double(pendingCount)
    }

    /// Listing a folder on iCloud Drive is slow enough to stutter the window if
    /// it runs on the main actor, and this one can hold thousands of files.
    func rescanFolder() async {
        let folder = config.folder
        // Mirrors the pipeline's own reuse rule. A row that errored, or that
        // produced no name, is not finished work — the next run picks it up
        // again, so counting it as analyzed made the Run pane announce
        // "0 대기 / 모두 분석했습니다" over screenshots it was about to redo.
        let analyzed = Set(
            rows.filter { !$0.hasError && !$0.proposed.isEmpty }
                .map(\.original.precomposedStringWithCanonicalMapping))
        let tally = await Task.detached(priority: .utility) {
            FolderScan.tally(in: folder, analyzed: analyzed)
        }.value
        candidateCount = tally.candidates
        pendingCount = tally.pending
        presentNames = tally.presentNames
    }

    /// The folder listing that `isApplied` reads. Until the first scan lands it
    /// is empty, and an empty set would declare every row already renamed —
    /// blanking the review list for a moment on every launch.
    private var scanReady: Bool { !presentNames.isEmpty }

    /// This row's rename already happened: the file no longer answers to the
    /// name the row was written under. `apply_renames.py` skips these, so
    /// nothing in the UI should count them as work.
    func isApplied(_ row: ReviewRow) -> Bool {
        scanReady && !presentNames.contains(row.original.precomposedStringWithCanonicalMapping)
    }

    /// True while this row is still something `이름 바꾸기` would act on.
    func isApplicable(_ row: ReviewRow) -> Bool {
        !isApplied(row) && !isSkipped(row) && !row.hasError && !row.proposed.isEmpty
    }

    var appliedCount: Int { rows.filter { isApplied($0) }.count }

    /// Rows that make `apply_renames.py` refuse the *entire* batch rather than
    /// skip themselves: a leftover analysis error, or no name to rename to.
    /// The pipeline collects these as problems and raises, so the app must not
    /// present Rename as available while one is outstanding.
    var blockingRows: [ReviewRow] {
        openRows.filter { !isSkipped($0) && ($0.hasError || $0.proposed.isEmpty) }
    }

    /// What the review screen is actually for: proposals not yet acted on.
    var openRows: [ReviewRow] { rows.filter { !isApplied($0) } }

    func reloadRows() {
        rows = ReviewTable.load(config.reviewCSVURL(for: config.selectedModel))
    }

    func selectModel(_ tag: String) {
        config.selectedModel = tag
        Task { await refresh() }
    }

    // MARK: - Model download

    func pull(_ tag: String) {
        guard pullingTag == nil else { return }
        pullingTag = tag
        pullStatus = tr("시작하는 중", "Starting")
        pullFraction = nil
        pullTask = Task {
            do {
                for try await tick in await ollama.pull(model: tag) {
                    pullStatus = tick.status
                    pullFraction = tick.fraction
                }
                pullingTag = nil
                pullFraction = nil
                await refresh()
                show(tr("\(tag) 내려받기를 완료했습니다.", "Finished downloading \(tag)."))
            } catch {
                pullingTag = nil
                pullFraction = nil
                show(error.localizedDescription, isError: true)
            }
        }
    }

    func cancelPull() {
        pullTask?.cancel()
        pullTask = nil
        pullingTag = nil
        pullStatus = ""
        pullFraction = nil
    }

    func delete(_ tag: String) {
        Task {
            do {
                try await ollama.delete(model: tag)
                await refresh()
                show(tr("\(tag)를 삭제했습니다.", "Deleted \(tag)."))
            } catch {
                show(error.localizedDescription, isError: true)
            }
        }
    }

    // MARK: - Run

    func startRun() {
        let model = config.selectedModel
        guard isInstalled(model) else {
            show(tr("\(model)이(가) 설치돼 있지 않습니다. 먼저 내려받으세요.",
                    "\(model) is not installed. Download it first."), isError: true)
            return
        }
        runner.start(config: config, model: model)
    }

    // MARK: - Apply / rollback

    func applyRenames(execute: Bool) async {
        let result = await RenameActions.apply(
            config: config, model: config.selectedModel, execute: execute)
        switch result {
        case .success(let text):
            if execute {
                show(tr("파일명을 변경했습니다. 되돌리기 기록이 저장됐습니다.",
                        "Renamed. A rollback record was saved."))
            } else {
                show(tr("사전 검사를 통과했습니다.\n\(text.suffix(400))",
                        "Pre-flight check passed.\n\(text.suffix(400))"))
            }
            await refresh()
        case .failure(let text):
            show(String(text.suffix(600)), isError: true)
        }
    }

    func rollbackLatest() async {
        guard let journal = latestJournal?.url else {
            show(tr("되돌릴 기록이 없습니다.", "There is no rollback record."), isError: true)
            return
        }
        let result = await RenameActions.rollback(config: config, journal: journal, execute: true)
        switch result {
        case .success:
            show(tr("\(journal.lastPathComponent) 기준으로 되돌렸습니다.",
                    "Rolled back using \(journal.lastPathComponent)."))
            await refresh()
        case .failure(let text):
            show(String(text.suffix(600)), isError: true)
        }
    }

    // MARK: - Files

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = config.folder
        panel.prompt = tr("선택", "Choose")
        panel.message = tr("스크린샷이 들어 있는 폴더를 선택하세요.",
                           "Choose the folder your screenshots are saved in.")
        if panel.runModal() == .OK, let url = panel.url {
            config.setFolder(url)
            Task { await refresh() }
        }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openFolder() {
        NSWorkspace.shared.open(config.folder)
    }

    func show(_ text: String, isError: Bool = false) {
        banner = Banner(text: text, isError: isError)
    }

    // MARK: - Updates

    #if canImport(Sparkle)
    /// Sparkle puts its progress and release-notes UI in windows of its own.
    /// Activating first keeps them in front of the main window instead of
    /// behind it, whichever app the menu was reached from.
    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
    }
    #endif
}

@main
struct ScreenshotRenamerApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        Window("Screenshot Renamer", id: "main") {
            ContentView()
                .environmentObject(state)
                .frame(minWidth: 940, minHeight: 660)
                .task { state.bootstrap() }
        }
        .defaultSize(width: 1100, height: 780)
        .commands {
            // The file menu's default "New"/"Close" entries mean nothing in a
            // single-window utility; what the keyboard should reach is the work.
            CommandGroup(replacing: .newItem) {}
            #if canImport(Sparkle)
            // Right under "About Screenshot Renamer" — where a Mac user goes
            // looking for this, and where every self-updating app puts it.
            CommandGroup(after: .appInfo) {
                Button(tr("업데이트 확인…", "Check for Updates…")) {
                    state.checkForUpdates()
                }
            }
            #endif
            CommandMenu(tr("분석", "Analysis")) {
                Button(tr("분석 시작", "Start analysis")) { state.startRun() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!state.canStart)
                Button(tr("중단", "Stop")) { state.runner.stop() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!state.runner.isRunning)
                Divider()
                Button(tr("새로고침", "Refresh")) { Task { await state.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
                Button(tr("폴더 열기", "Open folder")) { state.openFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView().environmentObject(state)
        }
    }
}
