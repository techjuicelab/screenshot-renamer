import AppKit
import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case run, review, models, log

    var id: String { rawValue }

    var title: String {
        switch self {
        case .run: return tr("실행", "Run")
        case .review: return tr("검토", "Review")
        case .models: return tr("모델", "Models")
        case .log: return tr("로그", "Log")
        }
    }

    var icon: String {
        switch self {
        case .run: return "play.circle"
        case .review: return "checklist"
        case .models: return "cube.box"
        case .log: return "text.alignleft"
        }
    }

    var subtitle: String {
        switch self {
        case .run:
            return tr("새로 생긴 스크린샷을 분석해 이름을 제안합니다",
                      "Analyzes new screenshots and proposes names")
        case .review:
            return tr("제안된 이름을 확인하고 실제 파일에 적용합니다",
                      "Check the proposals before they touch real files")
        case .models:
            return tr("분석에 쓸 로컬 비전 모델을 고르고 내려받습니다",
                      "Choose and download the local vision model to analyze with")
        case .log:
            return tr("실행 중 출력을 그대로 보여줍니다",
                      "Raw output from the running pipeline")
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 196, ideal: 210, max: 250)
        } detail: {
            VStack(spacing: 0) {
                header
                if let banner = state.banner {
                    BannerView(banner: banner) { state.banner = nil }
                        .padding(.horizontal, Theme.gutter)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Group {
                    switch state.pane {
                    case .run: RunPane()
                    case .review: ReviewPane()
                    case .models: ModelsPane()
                    case .log: LogPane()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .animation(.easeOut(duration: 0.18), value: state.banner?.id)
        }
    }

    private var header: some View {
        PaneHeader(state.pane.title, state.pane.subtitle) {
            if state.runner.isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(tr("분석 중", "Analyzing"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: $state.pane) {
                ForEach(Pane.allCases) { item in
                    Label(item.title, systemImage: item.icon)
                        .badge(item == .review ? state.reviewCount : 0)
                        .tag(item)
                }
            }
            .listStyle(.sidebar)

            Divider()
            MachineFooter()
        }
    }
}

/// Bottom-of-sidebar status. Answers the three questions that decide whether the
/// Start button will do anything: is Ollama up, how much memory is there, and
/// which folder is being watched.
struct MachineFooter: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("이 맥", "This Mac")).eyebrow()

            Text("\(Machine.displayName) · \(Fmt.memory(state.memoryGB))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)

            HStack(spacing: 5) {
                StatusDot(color: state.ollamaReachable ? Theme.pass : Theme.failure)
                Text(state.ollamaReachable
                     ? tr("Ollama 연결됨", "Ollama connected")
                     : tr("Ollama 없음", "Ollama not running"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            Button { state.chooseFolder() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                    Text(state.config.folder.lastPathComponent)
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
            .help(state.config.folder.path)

            Button { openSettings() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape")
                    Text(tr("설정", "Settings"))
                }
                .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

struct BannerView: View {
    let banner: AppState.Banner
    var dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(banner.isError ? Theme.failure : Theme.pass)
            Text(banner.text)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .help(tr("닫기", "Dismiss"))
        }
        .cardSurface(padding: 11)
    }
}

// MARK: - Run

struct RunPane: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                RunHeroCard()
                ModelSummaryCard()
                WarningStack()
                NextStepsCard()
            }
            .padding(.horizontal, Theme.gutter)
            .padding(.bottom, 24)
        }
    }
}

/// The one card that owns the screen: what is waiting, how far along it is, and
/// the single button that changes either.
struct RunHeroCard: View {
    @EnvironmentObject var state: AppState

    private var progress: RunProgress { state.runner.progress }
    private var running: Bool { state.runner.isRunning }

    /// Idle shows how much of what is *in the folder right now* has a proposal;
    /// running shows this batch. Both are honest fractions, and neither leaves
    /// an empty bar sitting on screen with nothing to say.
    private var barValue: Double? {
        if running { return progress.total > 0 ? progress.fraction : nil }
        guard state.candidateCount > 0 else { return nil }
        return Double(state.analyzedCandidateCount) / Double(state.candidateCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(running ? tr("이번 실행", "This run") : tr("정리 대상", "Waiting"))
                        .eyebrow()
                    headline
                }
                Spacer(minLength: 8)
                primaryButton
            }

            GradientBar(value: barValue)

            HStack(spacing: 12) {
                counter(progress.passed, tr("통과", "passed"), Theme.pass)
                counter(progress.review, tr("검토", "to check"), Theme.review)
                counter(progress.errors, tr("오류", "errors"), Theme.failure)
                Spacer(minLength: 8)
                if running {
                    // The counters restart at zero for each run, and with the
                    // big number showing "1 / 15" that read as though the 505
                    // rows already in the review table had been thrown away.
                    // Saying they are still there costs one line.
                    Text(runningTally)
                        .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                } else if !running, state.candidateCount > 0 {
                    Text(tr("정리 대상 \(Fmt.count(state.candidateCount))개 중 \(Fmt.count(state.analyzedCandidateCount))개 분석함",
                            "\(Fmt.count(state.analyzedCandidateCount)) of \(Fmt.count(state.candidateCount)) candidates analyzed"))
                        .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                }
            }

            currentLine
            stateMessage
        }
        .heroSurface()
    }

    private var runningTally: String {
        var parts: [String] = []
        if state.analyzedCount > 0 {
            parts.append(tr("검토표 \(Fmt.count(state.analyzedCount))개 그대로 있음",
                            "\(Fmt.count(state.analyzedCount)) already in the review list"))
        }
        if let eta = progress.etaHours {
            parts.append(Fmt.remaining(hours: eta))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var headline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if running {
                Text("\(progress.done)")
                    .font(.system(size: 36, weight: .semibold, design: .rounded)).monospacedDigit()
                if progress.total > 0 {
                    Text("/ \(progress.total)")
                        .font(.system(size: 14)).foregroundStyle(.secondary).monospacedDigit()
                }
            } else {
                Text(Fmt.count(state.pendingCount))
                    .font(.system(size: 36, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(tr("개 대기", state.pendingCount == 1 ? "screenshot" : "screenshots"))
                    .font(.system(size: 14)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var primaryButton: some View {
        if running {
            Button(state.runner.state == .stopping
                   ? tr("중단하는 중", "Stopping")
                   : tr("중단", "Stop")) {
                state.runner.stop()
            }
            .controlSize(.large)
            .disabled(state.runner.state == .stopping)
        } else {
            Button(tr("분석 시작", "Start analysis")) { state.startRun() }
                .buttonStyle(HeroButtonStyle(enabled: state.canStart))
                .disabled(!state.canStart)
        }
    }

    @ViewBuilder private var currentLine: some View {
        if !progress.current.isEmpty {
            FilenameView(name: progress.current, isProposal: false)
        } else if !progress.lastResult.isEmpty {
            FilenameView(name: progress.lastResult, isProposal: true)
        } else if !running {
            Text(idleHint).font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    /// Says the useful thing for the state the folder is actually in, rather
    /// than repeating the same sentence under a zero.
    private var idleHint: String {
        if state.candidateCount == 0 {
            return tr("이 폴더에 자동 저장명 스크린샷이 없습니다. 다른 폴더를 골라 보세요.",
                      "No auto-named screenshots in this folder. Try picking another one.")
        }
        if state.pendingCount == 0 {
            return tr("모두 분석했습니다. 아래에서 검토한 뒤 이름을 바꾸세요.",
                      "Everything is analyzed. Review below, then rename.")
        }
        // Answering "how long will this take" before the run starts is the
        // difference between pressing the button and not.
        if let projected = state.projectedSeconds(dimension: state.config.maxDimension) {
            let estimate = Fmt.duration(seconds: projected)
            return tr("현재 설정으로 약 \(estimate) 예상. 중단해도 다음 실행에서 이어집니다.",
                      "About \(estimate) at the current settings. Stopping is safe — the next run resumes.")
        }
        return tr("이미 처리한 파일은 다시 분석하지 않습니다. 중단해도 다음 실행에서 이어집니다.",
                  "Already-processed files are skipped. Stopping is safe — the next run resumes.")
    }

    @ViewBuilder private var stateMessage: some View {
        switch state.runner.state {
        case .finished(let message):
            Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
        case .failed(let message):
            Text(message).font(.system(size: 12)).foregroundStyle(Theme.failure)
        default: EmptyView()
        }
    }

    private func counter(_ value: Int, _ label: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            StatusDot(color: color)
            Text("\(value)").font(.system(size: 12, weight: .medium)).monospacedDigit()
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

/// Which model will do the work, stated in one line, with the escape hatch to
/// change it rather than a second full picker competing with the Models pane.
struct ModelSummaryCard: View {
    @EnvironmentObject var state: AppState

    private var model: String { state.config.selectedModel }
    private var entry: CatalogModel? { ModelCatalog.entry(for: model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(tr("분석 모델", "Model")).eyebrow()
                Spacer()
                Button(tr("모델 관리", "Manage models")) { state.pane = .models }
                    .buttonStyle(.link).font(.system(size: 11))
            }

            HStack(spacing: 9) {
                Picker("", selection: Binding(
                    get: { model },
                    set: { state.selectModel($0) }
                )) {
                    ForEach(state.pickerTags, id: \.self) { tag in
                        Text(state.isInstalled(tag) ? tag : "\(tag)  \(tr("(미설치)", "(not installed)"))")
                            .tag(tag)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 290)

                if !state.isInstalled(model) {
                    Button(tr("내려받기", "Download")) { state.pull(model) }
                        .disabled(state.pullingTag != nil || !state.ollamaReachable)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 5) {
                if let entry {
                    Chip(text: entry.korean.label, tone: entry.korean.tone)
                }
                Chip(text: state.isInstalled(model)
                     ? tr("설치됨", "Installed")
                     : tr("미설치", "Not installed"),
                     tone: state.isInstalled(model) ? .success : .neutral,
                     icon: state.isInstalled(model) ? "internaldrive.fill" : "arrow.down.circle")
                if let entry {
                    Text(tr("\(Fmt.gigabytes(entry.downloadGB)) 내려받기 · 약 \(Fmt.memory(entry.neededGB)) 상주",
                            "\(Fmt.gigabytes(entry.downloadGB)) download · ~\(Fmt.memory(entry.neededGB)) resident"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            if let entry {
                Text(entry.note).font(.system(size: 11)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .cardSurface()
    }
}

struct WarningStack: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let warning = ModelCatalog.sizeWarning(
                for: state.config.selectedModel, memoryGB: state.memoryGB) {
                WarnRow(icon: "memorychip", text: warning)
            }
            if !state.ollamaReachable {
                WarnRow(icon: "bolt.horizontal.circle",
                        text: tr("Ollama 서버에 연결할 수 없습니다. Ollama.app을 실행한 뒤 다시 시도하세요.",
                                 "Cannot reach Ollama. Open Ollama.app and try again."),
                        isError: true)
            }
            if let claim = state.foreignClaim {
                WarnRow(icon: "desktopcomputer.trianglebadge.exclamationmark",
                        text: tr("\(claim.host)에서 같은 폴더를 \(claim.model)로 분석하고 있습니다. 동시에 실행하면 결과가 섞입니다.",
                                 "\(claim.host) is analyzing this same folder with \(claim.model). Running both mixes the results."))
            }
            if !state.config.pipelineIsPresent {
                WarnRow(icon: "questionmark.folder",
                        text: tr("분석 스크립트를 찾을 수 없습니다. 앱을 다시 빌드하거나 폴더를 다시 고르세요.",
                                 "Could not find the analysis scripts. Rebuild the app or pick the folder again."),
                        isError: true)
            }
        }
    }
}

struct WarnRow: View {
    let icon: String
    let text: String
    var isError = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).foregroundStyle(isError ? Theme.failure : Theme.review)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .cardSurface(padding: 11)
    }
}

/// Analysis only proposes; renaming is a separate, deliberate act. Numbering the
/// two makes that ordering visible instead of leaving four same-weight buttons
/// in a row where the destructive one looks like the safe one.
struct NextStepsCard: View {
    @EnvironmentObject var state: AppState
    @State private var confirmApply = false
    @State private var confirmRollback = false
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("다음 단계", "Next")).eyebrow()

            step(2,
                 title: tr("검토", "Review"),
                 detail: state.rows.isEmpty
                    ? tr("아직 제안이 없습니다", "No proposals yet")
                    : tr("제안 \(Fmt.count(state.analyzedCount))개 · 확인 필요 \(Fmt.count(state.reviewCount))개",
                         "\(Fmt.count(state.analyzedCount)) proposals · \(Fmt.count(state.reviewCount)) need a look")) {
                Button(tr("검토 열기", "Open review")) { state.pane = .review }
                    .disabled(state.rows.isEmpty)
            }

            Divider()

            step(3, title: tr("적용", "Apply"), detail: applyDetail) {
                Button(tr("사전 검사", "Pre-flight")) {
                    Task { working = true; await state.applyRenames(execute: false); working = false }
                }
                .disabled(state.runner.isRunning || working || state.rows.isEmpty)
                .help(tr("파일은 하나도 바꾸지 않고 문제만 확인합니다.",
                         "Changes nothing. Runs every check the real rename runs."))
                Button(tr("이름 바꾸기", "Rename")) { confirmApply = true }
                    .disabled(state.runner.isRunning || working
                              || state.applicableCount == 0
                              || !state.blockingRows.isEmpty)
                    .help(state.blockingRows.isEmpty
                          ? tr("되돌리기 기록을 저장한 뒤 실제 파일명을 바꿉니다.",
                               "Saves a rollback record, then renames the real files.")
                          : tr("오류가 남은 \(Fmt.count(state.blockingRows.count))개 때문에 전체가 중단됩니다. 다시 분석하거나 제외하세요.",
                               "\(Fmt.count(state.blockingRows.count)) unresolved errors would abort the whole batch. Re-analyze or exclude them."))
            }

            Divider()

            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("되돌리기", "Roll back")).font(.system(size: 12, weight: .medium))
                    Text(state.latestJournal.map {
                        tr("최근 기록 \(Fmt.timestamp($0.date))",
                           "Latest record \(Fmt.timestamp($0.date))")
                    } ?? tr("되돌릴 기록이 없습니다", "No rollback record yet"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(tr("되돌리기", "Roll back")) { confirmRollback = true }
                    .controlSize(.small)
                    .disabled(state.runner.isRunning || working || state.latestJournal == nil)
            }
        }
        .cardSurface()
        .confirmationDialog(
            tr("검토표의 제안대로 파일명을 바꿉니다.", "Rename the files as proposed."),
            isPresented: $confirmApply, titleVisibility: .visible
        ) {
            Button(tr("바꾸기", "Rename"), role: .destructive) {
                Task { working = true; await state.applyRenames(execute: true); working = false }
            }
            Button(tr("취소", "Cancel"), role: .cancel) {}
        } message: {
            Text(applyMessage)
        }
        .confirmationDialog(
            tr("가장 최근 기록으로 파일명을 되돌립니다.", "Restore the names from the latest record."),
            isPresented: $confirmRollback, titleVisibility: .visible
        ) {
            Button(tr("되돌리기", "Roll back"), role: .destructive) {
                Task { await state.rollbackLatest() }
            }
            Button(tr("취소", "Cancel"), role: .cancel) {}
        }
    }

    /// What the third step is actually offering. A review table can be mostly
    /// history: after a rename the rows stay but the files they name are gone.
    private var applyDetail: String {
        if !state.blockingRows.isEmpty {
            return tr("오류가 남은 \(Fmt.count(state.blockingRows.count))개를 먼저 정리해야 합니다",
                      "\(Fmt.count(state.blockingRows.count)) unresolved errors must be cleared first")
        }
        if state.applicableCount == 0 {
            return state.appliedCount > 0
                ? tr("\(Fmt.count(state.appliedCount))개 모두 적용을 마쳤습니다",
                     "All \(Fmt.count(state.appliedCount)) have already been applied")
                : tr("바꿀 항목이 없습니다", "Nothing to rename")
        }
        var text = tr("\(Fmt.count(state.applicableCount))개를 바꿉니다",
                      "Renames \(Fmt.count(state.applicableCount))")
        if state.appliedCount > 0 {
            text += tr(" · 적용 완료 \(Fmt.count(state.appliedCount))개",
                       " · \(Fmt.count(state.appliedCount)) already applied")
        }
        if state.skippedCount > 0 {
            text += tr(" · 제외 \(Fmt.count(state.skippedCount))개",
                       " · \(Fmt.count(state.skippedCount)) excluded")
        }
        return text
    }

    /// The dialog has to name the real count, not the table's row count.
    ///
    /// It used to say `rows.count`, which counts proposals rather than pending
    /// work — so a table of 1,624 rows that had all been applied months ago
    /// announced "1,624개의 파일명을 바꿉니다" when the pipeline would have
    /// renamed nothing at all. A confirmation that overstates what it is about
    /// to do is worse than no confirmation.
    private var applyMessage: String {
        var text = tr("\(Fmt.count(state.applicableCount))개의 파일명을 바꿉니다.",
                      "\(Fmt.count(state.applicableCount)) files will be renamed.")
        let flagged = state.rows.filter { $0.needsReview && state.isApplicable($0) }.count
        if flagged > 0 {
            text += tr(" 검토 표시된 \(Fmt.count(flagged))개도 포함됩니다.",
                       " That includes \(Fmt.count(flagged)) flagged for a look.")
        }
        if state.appliedCount > 0 {
            text += tr(" 이미 적용된 \(Fmt.count(state.appliedCount))개는 건드리지 않습니다.",
                       " The \(Fmt.count(state.appliedCount)) already applied are untouched.")
        }
        if state.skippedCount > 0 {
            text += tr(" 제외한 \(Fmt.count(state.skippedCount))개는 그대로 둡니다.",
                       " The \(Fmt.count(state.skippedCount)) you excluded stay as they are.")
        }
        return text + tr(" 되돌리기 기록을 먼저 저장합니다.",
                         " A rollback record is saved first.")
    }

    private func step(
        _ number: Int, title: String, detail: String,
        @ViewBuilder actions: () -> some View
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
                .frame(width: 18, height: 18)
                .background(Theme.accent.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) { actions() }
        }
    }
}

// MARK: - Review

enum ReviewFilter: String, CaseIterable, Identifiable {
    case needsAttention, all, errors

    var id: String { rawValue }

    var label: String {
        switch self {
        case .needsAttention: return tr("확인 필요", "Needs a look")
        case .all: return tr("전체", "All")
        case .errors: return tr("오류", "Errors")
        }
    }
}

struct ReviewPane: View {
    @EnvironmentObject var state: AppState
    @State private var query = ""
    // Defaults to the flagged subset: nobody reads a thousand proposals, and the
    // model already said which ones it was unsure about.
    @State private var filter: ReviewFilter = .needsAttention
    @State private var previewIndex: Int?
    // Applied rows are history, not work. They stay in the manifest forever, so
    // without this a folder renamed months ago greets you with a thousand
    // decisions you already made.
    @State private var showApplied = false

    private var filtered: [ReviewRow] {
        let base = showApplied ? state.rows : state.openRows
        return base.filter { row in
            let matchesFilter: Bool
            switch filter {
            case .all: matchesFilter = true
            case .errors: matchesFilter = row.hasError
            case .needsAttention: matchesFilter = row.needsReview || row.hasError
            }
            guard matchesFilter else { return false }
            // Search what the card shows. Matching only `proposed` meant typing
            // the name you had just edited found nothing.
            return query.isEmpty
                || row.original.localizedCaseInsensitiveContains(query)
                || row.proposed.localizedCaseInsensitiveContains(query)
                || state.effectiveName(for: row).localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if state.rows.isEmpty {
                emptyState(icon: "checklist",
                           title: tr("아직 제안된 이름이 없습니다", "No proposals yet"),
                           detail: tr("‘실행’에서 분석을 시작하면 여기에 쌓입니다.",
                                      "Start an analysis on the Run pane and they appear here."),
                           tint: .secondary)
            } else if state.openRows.isEmpty && !showApplied {
                emptyState(icon: "checkmark.seal",
                           title: tr("모두 적용을 마쳤습니다", "Everything has been applied"),
                           detail: tr("\(Fmt.count(state.appliedCount))개의 이름이 이미 파일에 반영됐습니다. ⋯ 메뉴에서 지난 내역을 볼 수 있습니다.",
                                      "\(Fmt.count(state.appliedCount)) names are already on the files. See the past ones from the ⋯ menu."),
                           tint: Theme.pass)
            } else if filtered.isEmpty {
                // Say why the list is empty. The all-clear sentence is only
                // true when nothing is filtering — a search with no hits, or
                // the Errors tab on a clean batch, is not "every proposal
                // passed".
                if !query.isEmpty {
                    emptyState(icon: "magnifyingglass",
                               title: tr("검색 결과가 없습니다", "No matches"),
                               detail: tr("‘\(query)’와 일치하는 파일명이 없습니다.",
                                          "No filename matches “\(query)”."),
                               tint: .secondary)
                } else if filter == .errors {
                    emptyState(icon: "checkmark.circle",
                               title: tr("오류가 없습니다", "No errors"),
                               detail: tr("분석에 실패한 항목이 없습니다.",
                                          "Nothing failed to analyze."),
                               tint: Theme.pass)
                } else {
                    emptyState(icon: "checkmark.circle",
                               title: tr("확인할 항목이 없습니다", "Nothing to check"),
                               detail: tr("모든 제안이 통과했습니다. ‘실행’에서 이름 바꾸기를 눌러도 됩니다.",
                                          "Every proposal passed. You can rename from the Run pane."),
                               tint: Theme.pass)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { index, row in
                            RenameCard(row: row, folder: state.config.folder) {
                                previewIndex = index
                            }
                        }
                    }
                    .padding(.horizontal, Theme.gutter)
                    .padding(.bottom, 24)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { previewIndex != nil },
            set: { if !$0 { previewIndex = nil } }
        )) {
            ReviewPreview(rows: filtered,
                          index: Binding(get: { previewIndex ?? 0 },
                                         set: { previewIndex = $0 }),
                          folder: state.config.folder)
                .environmentObject(state)
        }
    }

    /// Edits and exclusions only appear once they exist — a row of zeroes would
    /// be noise on the common path.
    private var reviewTally: String {
        let open = state.openRows.count
        var parts = [
            tr("남은 항목 \(Fmt.count(open))", "\(Fmt.count(open)) open"),
            tr("검토 \(Fmt.count(state.reviewCount))", "\(Fmt.count(state.reviewCount)) to check"),
        ]
        if state.errorCount > 0 {
            parts.append(tr("오류 \(Fmt.count(state.errorCount))",
                            "\(Fmt.count(state.errorCount)) errors"))
        }
        if state.appliedCount > 0 {
            parts.append(tr("적용됨 \(Fmt.count(state.appliedCount))",
                            "\(Fmt.count(state.appliedCount)) applied"))
        }
        if state.editedCount > 0 {
            parts.append(tr("수정 \(Fmt.count(state.editedCount))",
                            "\(Fmt.count(state.editedCount)) edited"))
        }
        if state.skippedCount > 0 {
            parts.append(tr("제외 \(Fmt.count(state.skippedCount))",
                            "\(Fmt.count(state.skippedCount)) excluded"))
        }
        return parts.joined(separator: " · ")
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("", selection: $filter) {
                ForEach(ReviewFilter.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            TextField(tr("파일명 검색", "Search filenames"), text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)

            Spacer(minLength: 8)

            Text(reviewTally)
                .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()

            Menu {
                Toggle(tr("적용 완료된 항목도 보기", "Show applied items"), isOn: $showApplied)
                Divider()
                Button(tr("새로고침", "Refresh")) { state.reloadRows() }
                Button(tr("CSV를 Finder에서 보기", "Reveal CSV in Finder")) {
                    state.revealInFinder(state.config.reviewCSVURL(for: state.config.selectedModel))
                }
                Button(tr("감시 폴더 열기", "Open watched folder")) { state.openFolder() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, Theme.gutter)
        .padding(.bottom, 12)
    }

    private func emptyState(icon: String, title: String, detail: String, tint: Color) -> some View {
        VStack(spacing: 7) {
            Spacer()
            Image(systemName: icon).font(.system(size: 26)).foregroundStyle(tint)
            Text(title).font(.system(size: 13, weight: .medium))
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

/// The signature element: one rename, shown as the before → after pair the app
/// exists to produce, next to the picture it describes.
///
/// The thumbnail is the whole point of the card. Judging "does this name match
/// this screenshot" from text alone means opening Finder for every row.
struct RenameCard: View {
    let row: ReviewRow
    let folder: URL
    var onPreview: () -> Void = {}

    @EnvironmentObject var state: AppState
    @State private var editing = false
    @State private var draft = ""
    @State private var hoveringName = false
    @FocusState private var focused: Bool

    private var name: String { state.effectiveName(for: row) }
    private var skipped: Bool { state.isSkipped(row) }
    private var applied: Bool { state.isApplied(row) }
    private var edited: Bool { !skipped && name != row.proposed }

    /// Before the rename the file answers to `original`; after it, to the name
    /// that will be applied. Both are offered so the row keeps its picture
    /// either way.
    private var candidates: [URL] {
        [row.original, name]
            .filter { !$0.isEmpty }
            .map { folder.appendingPathComponent($0) }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            // The thumbnail is the shortcut to actually seeing the screenshot.
            // Judging a name against a 56-point tile is not review.
            Button(action: onPreview) {
                ScreenshotThumbnail(candidates: candidates)
            }
            .buttonStyle(.plain)
            .help(tr("클릭하면 크게 봅니다", "Click to view it large"))

            VStack(alignment: .leading, spacing: 5) {
                FilenameView(name: row.original, isProposal: false)

                if row.hasError {
                    Text(row.error).font(.system(size: 11)).foregroundStyle(Theme.failure)
                } else {
                    proposalLine
                    if !row.rationale.isEmpty, !editing {
                        Text(row.rationale)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                if !row.warnings.isEmpty, !editing {
                    Text(row.warnings).font(.system(size: 10)).foregroundStyle(Theme.review)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 4) {
                if applied {
                    Chip(text: tr("적용됨", "Applied"), tone: .success, icon: "checkmark")
                } else if skipped {
                    Chip(text: tr("제외됨", "Excluded"), tone: .neutral, icon: "minus.circle")
                } else if edited {
                    Chip(text: tr("수정함", "Edited"), tone: .accent, icon: "pencil")
                } else {
                    Chip(text: row.statusLabel,
                         tone: row.hasError ? .danger : (row.needsReview ? .warning : .success))
                }
                if let confidence = row.confidence, !edited, !skipped {
                    Text(String(format: "%.2f", confidence))
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                }
                if !row.privacy.isEmpty {
                    Chip(text: row.privacy, tone: .neutral, icon: "eye.slash")
                }
                Spacer(minLength: 6)
                excludeButton
            }
        }
        .cardSurface(padding: 12)
        .opacity(skipped ? 0.55 : 1)
        .contextMenu {
            Button(tr("Finder에서 보기", "Reveal in Finder")) {
                if let url = ScreenshotThumbnail.firstReadable(candidates) {
                    state.revealInFinder(url)
                }
            }
            .disabled(ScreenshotThumbnail.firstReadable(candidates) == nil)
            Button(tr("이름 복사", "Copy name")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(name, forType: .string)
            }
            .disabled(name.isEmpty)
            if edited {
                Divider()
                Button(tr("모델 제안으로 되돌리기", "Restore the model's name")) {
                    state.resetOverride(row)
                }
            }
        }
    }

    /// The proposed name *is* the edit control — clicking it starts editing.
    /// A separate pencil button sat a few points from the exclude button, and
    /// two small glyphs that close together are a misclick waiting to happen
    /// when one of them takes a file out of the batch.
    @ViewBuilder private var proposalLine: some View {
        if editing {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
                TextField("", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                    .focused($focused)
                    .onSubmit(commit)
                Button(tr("저장", "Save"), action: commit)
                    .controlSize(.small).keyboardShortcut(.defaultAction)
                Button(tr("취소", "Cancel")) { editing = false }.controlSize(.small)
            }
        } else {
            Button(action: beginEditing) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 9)).foregroundStyle(.tertiary).padding(.top, 2)
                    FilenameView(name: name, isProposal: true, selectable: false)
                        .strikethrough(skipped, color: .secondary)
                    if hoveringName, !skipped {
                        Image(systemName: "pencil")
                            .font(.system(size: 9)).foregroundStyle(Theme.accent).padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hoveringName && !skipped ? Theme.accent.opacity(0.10) : .clear))
                .padding(.horizontal, -5).padding(.vertical, -2)
            }
            .buttonStyle(.plain)
            .disabled(skipped || applied)
            .onHover { hoveringName = $0 }
            .help(applied
                  ? tr("이미 적용된 이름입니다", "This name is already on the file")
                  : tr("클릭해서 이름 고치기", "Click to edit this name"))
        }
    }

    /// Red and worded, not a bare glyph. "Exclude" is the only destructive-ish
    /// control on the card, and it must not read as a trash can — nothing here
    /// deletes a screenshot, it only leaves one out of the rename.
    @ViewBuilder private var excludeButton: some View {
        // Nothing to exclude once the rename has happened; the only honest
        // action left on an applied row is rolling the whole batch back.
        //
        // Error rows *do* get the control: an unresolved error aborts the whole
        // apply, so excluding it is the one way to clear the blocker from here.
        if !editing, !applied {
            Button {
                state.setSkipped(row, !skipped)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: skipped ? "arrow.uturn.backward" : "xmark.circle")
                    Text(skipped ? tr("되돌리기", "Undo") : tr("제외", "Exclude"))
                }
                .font(.system(size: 10, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(skipped ? Color.secondary : Theme.failure)
            .help(skipped
                  ? tr("다시 이름 변경 대상에 넣습니다.", "Put this back in the rename.")
                  : tr("이 파일만 이름을 바꾸지 않습니다. 파일은 지워지지 않습니다.",
                       "Leaves this one file alone. Nothing is deleted."))
        }
    }

    private func beginEditing() {
        draft = name
        editing = true
        focused = true
    }

    private func commit() {
        state.editProposal(row, to: draft)
        editing = false
    }
}

/// The screen where review actually happens: the picture at a size you can read,
/// the name under it, and the two decisions — accept, or change it — in reach
/// without going back to the list.
struct ReviewPreview: View {
    let rows: [ReviewRow]
    @Binding var index: Int
    let folder: URL

    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var row: ReviewRow? { rows.indices.contains(index) ? rows[index] : nil }

    private func candidates(_ row: ReviewRow) -> [URL] {
        [row.original, state.effectiveName(for: row)]
            .filter { !$0.isEmpty }
            .map { folder.appendingPathComponent($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Close lives outside the `if`. It used to sit inside `header(row)`,
            // so when the list shrank under an open sheet — excluding the last
            // flagged row does exactly that — the view fell to the else branch
            // and took the only way out with it.
            topBar
            if let row {
                FullPreviewImage(candidates: candidates(row))
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                footer(row)
            } else {
                Text(tr("표시할 항목이 없습니다.", "Nothing to show."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 860, idealWidth: 1080, minHeight: 620, idealHeight: 820)
        .onChange(of: rows.count) { _, count in
            if count == 0 { dismiss() } else { index = min(index, count - 1) }
        }
        // Keyed on the row, not on `onAppear`. The sheet can be built before the
        // review table has finished loading, and a one-shot `onAppear` then ran
        // against an empty list and left the name field blank for good.
        .task(id: row?.id) { syncDraft() }
    }

    private var topBar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                if let row {
                    FilenameView(name: row.original, isProposal: false, size: 12)
                    if !row.rationale.isEmpty {
                        Text(row.rationale).font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            if !rows.isEmpty {
                Text("\(min(index + 1, rows.count)) / \(rows.count)")
                    .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
            }
            Button(tr("닫기", "Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    private func footer(_ row: ReviewRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !row.warnings.isEmpty {
                Text(row.warnings).font(.system(size: 11)).foregroundStyle(Theme.review)
            }

            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                TextField("", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .focused($focused)
                    .onSubmit { commit(row) }
                    .disabled(state.isSkipped(row))
                Button(tr("저장", "Save")) { commit(row) }
                    .disabled(state.isSkipped(row) || draft == state.effectiveName(for: row))
            }

            HStack(spacing: 8) {
                Button {
                    state.setSkipped(row, !state.isSkipped(row))
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: state.isSkipped(row)
                              ? "arrow.uturn.backward" : "xmark.circle")
                        Text(state.isSkipped(row)
                             ? tr("제외 되돌리기", "Undo exclude")
                             : tr("제외", "Exclude"))
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(state.isSkipped(row) ? Color.secondary : Theme.failure)

                if state.effectiveName(for: row) != row.proposed, !state.isSkipped(row) {
                    Button(tr("모델 제안으로", "Model's name")) {
                        state.resetOverride(row)
                        draft = row.proposed
                    }
                    .buttonStyle(.link).font(.system(size: 11))
                }

                Spacer()

                Button {
                    state.revealInFinder(
                        ScreenshotThumbnail.firstReadable(candidates(row)) ?? folder)
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help(tr("Finder에서 보기", "Reveal in Finder"))

                // Arrow keys rather than a modifier chord: this is a list you
                // walk through, and the hands should stay off the mouse.
                Button {
                    index = max(0, index - 1)
                } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(index == 0)
                Button {
                    index = min(rows.count - 1, index + 1)
                } label: { Image(systemName: "chevron.right") }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(index >= rows.count - 1)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 18)
    }

    private func syncDraft() {
        guard let row else { return }
        draft = state.effectiveName(for: row)
        focused = false
    }

    private func commit(_ row: ReviewRow) {
        state.editProposal(row, to: draft)
    }
}

// MARK: - Models

struct ModelsPane: View {
    @EnvironmentObject var state: AppState
    @State private var customTag = ""
    @State private var confirmDelete: String?
    @State private var onlyFitting = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Toggle(tr("이 맥에서 돌아가는 것만", "Only what fits this Mac"), isOn: $onlyFitting)
                    .toggleStyle(.checkbox)
                Spacer()
                Text(tr("메모리 \(Fmt.memory(state.memoryGB))", "\(Fmt.memory(state.memoryGB)) memory"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.gutter)
            .padding(.bottom, 10)

            if let tag = state.pullingTag {
                PullCard(tag: tag)
                    .padding(.horizontal, Theme.gutter).padding(.bottom, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(ModelCatalog.families, id: \.self) { family in
                        let variants = ModelCatalog.variants(of: family)
                            .filter { !onlyFitting || $0.fits(memoryGB: state.memoryGB) }
                        if !variants.isEmpty {
                            Text(family).eyebrow().padding(.top, 10)
                            ForEach(variants) { entry in
                                ModelCard(entry: entry, confirmDelete: $confirmDelete)
                            }
                        }
                    }

                    let extras = state.installedVision.map(\.name)
                        .filter { name in !ModelCatalog.all.contains { $0.tag == name } }
                    if !extras.isEmpty {
                        Text(tr("목록에 없는 설치된 모델", "Installed but not in the catalog"))
                            .eyebrow().padding(.top, 14)
                        ForEach(extras, id: \.self) { tag in
                            HStack(spacing: 8) {
                                Text(tag).font(.system(size: 12, design: .monospaced))
                                Spacer()
                                Button(tr("사용", "Use")) { state.selectModel(tag) }
                                    .controlSize(.small)
                                    .disabled(state.config.selectedModel == tag)
                                Button(tr("삭제", "Delete"), role: .destructive) { confirmDelete = tag }
                                    .controlSize(.small)
                            }
                            .cardSurface(padding: 11)
                        }
                    }

                    addCard
                }
                .padding(.horizontal, Theme.gutter)
                .padding(.bottom, 24)
            }
        }
        .confirmationDialog(
            tr("모델을 삭제합니다.", "Delete this model."),
            isPresented: Binding(get: { confirmDelete != nil },
                                 set: { if !$0 { confirmDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button(tr("삭제", "Delete"), role: .destructive) {
                if let tag = confirmDelete { state.delete(tag) }
                confirmDelete = nil
            }
            Button(tr("취소", "Cancel"), role: .cancel) { confirmDelete = nil }
        } message: {
            Text(tr("\(confirmDelete ?? "")를 디스크에서 지웁니다. 필요하면 다시 내려받을 수 있습니다.",
                    "Removes \(confirmDelete ?? "") from disk. You can download it again later."))
        }
    }

    private var addCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("직접 추가", "Add by tag")).eyebrow()
            Text(tr("목록에 없는 새 모델도 태그를 입력하면 내려받아 쓸 수 있습니다. 추가한 태그는 모든 맥에서 보입니다.",
                    "Any tag works, including models released after this build. Added tags show up on every Mac sharing the folder."))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("qwen3-vl:8b", text: $customTag)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                    .font(.system(size: 12, design: .monospaced))
                Button(tr("추가하고 내려받기", "Add and download")) {
                    let tag = customTag.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !tag.isEmpty else { return }
                    state.config.addCustomModel(tag)
                    state.pull(tag)
                    customTag = ""
                }
                .disabled(customTag.isEmpty || state.pullingTag != nil || !state.ollamaReachable)
            }
        }
        .cardSurface()
        .padding(.top, 14)
    }
}

struct PullCard: View {
    @EnvironmentObject var state: AppState
    let tag: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(tag).font(.system(size: 12, weight: .medium, design: .monospaced))
                Text(state.pullStatus).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                if let fraction = state.pullFraction {
                    Text("\(Int(fraction * 100))%")
                        .font(.system(size: 11, design: .monospaced)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Button(tr("취소", "Cancel")) { state.cancelPull() }.controlSize(.small)
            }
            GradientBar(value: state.pullFraction)
        }
        .cardSurface(padding: 12)
    }
}

struct ModelCard: View {
    @EnvironmentObject var state: AppState
    let entry: CatalogModel
    @Binding var confirmDelete: String?

    private var fits: Bool { entry.fits(memoryGB: state.memoryGB) }
    private var installed: Bool { state.isInstalled(entry.tag) }
    private var selected: Bool { state.config.selectedModel == entry.tag }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Chip(text: entry.quant, tone: .neutral)
                    Text(entry.tag).font(.system(size: 12, weight: .medium, design: .monospaced))
                    if installed {
                        Image(systemName: "internaldrive.fill")
                            .font(.system(size: 9)).foregroundStyle(.tertiary)
                            .help(tr("이 맥에 설치됨", "Installed on this Mac"))
                    }
                    if entry.isTight(memoryGB: state.memoryGB) {
                        Chip(text: tr("여유 없음", "Tight fit"), tone: .warning)
                    }
                    if !fits {
                        Chip(text: tr("메모리 부족", "Too large"), tone: .danger)
                    }
                }
                HStack(spacing: 5) {
                    Chip(text: entry.korean.label, tone: entry.korean.tone)
                    Text(tr("\(Fmt.gigabytes(entry.downloadGB)) 내려받기 · 약 \(Fmt.memory(entry.neededGB)) 상주",
                            "\(Fmt.gigabytes(entry.downloadGB)) download · ~\(Fmt.memory(entry.neededGB)) resident"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text(entry.note).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(2)
            }
            .opacity(fits ? 1 : 0.5)

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 5) {
                if installed {
                    Button(selected ? tr("사용 중", "In use") : tr("사용", "Use")) {
                        state.selectModel(entry.tag)
                    }
                    .controlSize(.small).disabled(selected)
                    Button(tr("삭제", "Delete"), role: .destructive) { confirmDelete = entry.tag }
                        .controlSize(.small)
                } else {
                    Button(tr("내려받기", "Download")) { state.pull(entry.tag) }
                        .controlSize(.small)
                        .disabled(state.pullingTag != nil || !state.ollamaReachable)
                }
            }
        }
        .cardSurface(padding: 12)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius)
                .strokeBorder(selected ? Theme.accent.opacity(0.75) : .clear, lineWidth: 1.5))
    }
}

// MARK: - Log

struct LogPane: View {
    @EnvironmentObject var state: AppState
    @State private var follow = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Toggle(tr("자동 스크롤", "Follow output"), isOn: $follow).toggleStyle(.checkbox)
                Spacer()
                Button(tr("복사", "Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.runner.tail.joined(separator: "\n"),
                                                   forType: .string)
                }
                .controlSize(.small)
                .disabled(state.runner.tail.isEmpty)
                Button(tr("로그 파일 열기", "Reveal log file")) {
                    state.revealInFinder(state.config.logURL)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, Theme.gutter).padding(.bottom, 10)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if state.runner.tail.isEmpty {
                            Text(tr("실행을 시작하면 출력이 여기에 나타납니다.",
                                    "Output appears here once a run starts."))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                        }
                        ForEach(Array(state.runner.tail.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(12)
                }
                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.hairline, lineWidth: 1))
                .padding(.horizontal, Theme.gutter)
                .padding(.bottom, 24)
                .onChange(of: state.runner.lineCounter) { _, _ in
                    let count = state.runner.tail.count
                    guard follow, count > 0 else { return }
                    withAnimation { proxy.scrollTo(count - 1, anchor: .bottom) }
                }
            }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var state: AppState

    /// Longest edge the pipeline downsizes to before the first pass. Lower is
    /// faster and blinder; the pipeline re-reads anything it was unsure about at
    /// full resolution anyway, so this trades speed against how often that
    /// second pass is needed.
    private let dimensions = [1200, 1600, 2000, 2600, 3200]

    /// "2000px · 실측 15초/장" — the number is the whole reason the picker is
    /// answerable. Measured values come from this folder's manifest; the rest
    /// are scaled from it and say so.
    private func resolutionLabel(_ value: Int) -> String {
        let base = tr("최대 \(value)px", "\(value)px max")
        guard let (seconds, isMeasured) = state.throughput?.label(for: value) else { return base }
        let pace = Fmt.pace(seconds: seconds)
        return isMeasured
            ? tr("\(base) · 실측 \(pace)", "\(base) · \(pace) measured")
            : tr("\(base) · 추정 \(pace)", "\(base) · ~\(pace) est.")
    }

    private var resolutionFooter: String {
        let rule = tr("해상도를 낮추면 빨라지지만 조밀한 화면에서 글자를 놓칠 수 있습니다. 확신이 낮은 항목은 원본 해상도로 다시 분석합니다.",
                      "Lower is faster but misses small text in dense screens. Anything the model is unsure about is re-read at full resolution regardless.")
        guard let throughput = state.throughput, let reference = throughput.reference else {
            return rule
        }
        let source = tr("\(Fmt.count(reference.samples))건 실측 기준 (\(throughput.model)).",
                        "Based on \(Fmt.count(reference.samples)) measured runs of \(throughput.model).")
        let caveat = tr("추정치는 모든 이미지가 상한까지 축소된다고 가정하므로, 이미 작은 이미지가 많으면 실제 차이는 이보다 작습니다.",
                        "Estimates assume every screenshot is larger than the cap; where many are already smaller, the real difference is smaller too.")
        return "\(rule)\n\(source) \(caveat)"
    }

    var body: some View {
        Form {
            Section {
                // Not LabeledContent: an absolute path is too long for a
                // trailing value column and ends up wrapping into two ragged
                // right-aligned lines. It reads as a path when it gets the full
                // width and a left edge.
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("감시 폴더", "Watched folder")).font(.system(size: 12))
                    Text(state.config.folder.path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) {
                        Button(tr("변경", "Change")) { state.chooseFolder() }
                        Button(tr("열기", "Open")) { state.openFolder() }
                    }
                    .controlSize(.small)
                }
            } footer: {
                Text(tr("설정과 분석 기록은 이 폴더 안 `.screenshot-renamer`에 저장됩니다. 폴더가 iCloud Drive에 있으면 다른 맥에서 이어서 쓸 수 있습니다.",
                        "Settings and analysis history live in `.screenshot-renamer` inside this folder. Put it in iCloud Drive and another Mac picks up where this one left off."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            Section {
                Picker(tr("분석 해상도", "Analysis resolution"), selection: Binding(
                    get: { state.config.maxDimension },
                    set: { state.config.maxDimension = $0 }
                )) {
                    ForEach(dimensions, id: \.self) { value in
                        Text(resolutionLabel(value)).tag(value)
                    }
                }
                if let projection = state.projectedSeconds(dimension: state.config.maxDimension) {
                    LabeledContent(tr("대기 \(Fmt.count(state.pendingCount))장 예상",
                                      "Estimated for \(Fmt.count(state.pendingCount)) waiting")) {
                        Text(Fmt.duration(seconds: projection))
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    }
                }
                Picker(tr("언어", "Language"), selection: $state.language) {
                    ForEach(Language.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text(resolutionFooter)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            Section {
                LabeledContent(tr("분석 스크립트", "Analysis scripts")) {
                    Text(state.config.usesFolderPipeline
                         ? tr("감시 폴더의 사본을 사용 중", "Using the copy in the watched folder")
                         : tr("앱에 내장된 사본을 사용 중", "Using the copy bundled with the app"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                LabeledContent("Ollama") {
                    Text(OllamaClient.baseURL().absoluteString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } footer: {
                Text(tr("감시 폴더 안 `.screenshot-renamer`에 스크립트가 있으면 그쪽이 우선합니다. 프롬프트나 이름 규칙을 직접 고칠 때 쓰는 경로입니다.",
                        "Scripts inside `.screenshot-renamer` win over the bundled copy. That is the hook for editing the prompt or the naming rules yourself."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }
}
