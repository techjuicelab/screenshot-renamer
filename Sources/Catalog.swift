import Foundation

// Curated list of vision models, grouped by family and quantization.
//
// Every tag and download size below was read off ollama.com/library/<name>/tags
// rather than recalled. The catalog is only a convenience: any tag can still be
// typed in by hand, so a model released after this build works without an app
// update — which is the point on a machine bought next year.
//
// Notes describe the *model*, never the machine this was written on. Whether a
// model fits is computed from the real memory of whichever Mac is running the
// app, so a sentence like "tight on 32 GB" baked into the text would be wrong
// for most readers and redundant for the rest.

struct CatalogModel: Identifiable, Hashable {
    /// Honest provenance, not marketing.
    ///
    /// Vendor pages are a bad source here: the Ollama qwen3.5 card says only
    /// "201 languages and dialects" and never names Korean, and the qwen3-vl
    /// card says "OCR now supports 32 languages" without listing them. So the
    /// labels below mean exactly what they say — either this catalog's author
    /// ran the model on real Korean screenshots, or a published Korean benchmark
    /// (KMMMU, arXiv 2604.13058) measured it, or neither.
    ///
    /// This matters more than it looks: the bundled pipeline writes Korean
    /// filenames, so a model that cannot read Korean produces confident nonsense
    /// rather than an obvious failure.
    enum KoreanSupport: String, Hashable {
        case measured, benchmarked, untested, weak

        var label: String {
            switch self {
            case .measured: return tr("한국어 실측함", "Korean verified")
            case .benchmarked: return tr("한국어 벤치마크 있음", "Korean benchmarked")
            case .untested: return tr("한국어 미검증", "Korean untested")
            case .weak: return tr("한국어 취약", "Weak Korean")
            }
        }

        var tone: ChipTone {
            switch self {
            case .measured: return .success
            case .benchmarked: return .accent
            case .untested: return .neutral
            case .weak: return .warning
            }
        }

        var isUsableForKorean: Bool { self != .weak }
    }

    var tag: String
    var family: String
    /// Short quantization label shown in the variant row.
    var quant: String
    var downloadGB: Double
    var korean: KoreanSupport
    var note: String

    var id: String { tag }

    /// Resident size, not download size — weights plus KV cache.
    ///
    /// Calibrated against a real reading, not a guess: `ollama ps` reports
    /// **18 GB / 100% GPU** for a 17 GB download at a 32K context. So the
    /// overhead is about 6%, not the 25% an earlier version assumed — that
    /// version inflated 17 GB into "about 20 GB" and wrongly warned about a
    /// model that runs fine.
    var neededGB: Double { downloadGB * 1.05 + 0.3 }

    /// macOS reserves the rest of unified memory for everything else; the
    /// default Metal wired limit lands near 68% of physical RAM (observed via
    /// `sysctl iogpu.wired_limit_mb` at its 0/default setting).
    func fits(memoryGB: Double) -> Bool { neededGB <= memoryGB * 0.68 }

    /// Fits, but with little room left — worth a visual note rather than a hard
    /// exclusion. Tuned so the measured 18 GB case is NOT flagged and a 21 GB
    /// resident model on the same machine is.
    func isTight(memoryGB: Double) -> Bool {
        fits(memoryGB: memoryGB) && neededGB > memoryGB * 0.62
    }
}

enum ModelCatalog {
    /// Computed, not stored. A `static let` would capture whichever language was
    /// active at first access and keep serving it after the user switches.
    ///
    /// Ordered smallest family first; within a family, smallest variant first.
    static var all: [CatalogModel] {
        [
            // ── tiny ─────────────────────────────────────────────
            .init(tag: "moondream:1.8b", family: "moondream",
                  quant: tr("기본", "default"), downloadGB: 1.7, korean: .weak,
                  note: tr("가장 가벼움. 영어 위주라 한국어 스크린샷에는 권장하지 않음",
                           "Lightest of all. English-oriented; not recommended for Korean screenshots")),
            .init(tag: "granite3.2-vision:2b", family: "granite vision",
                  quant: tr("기본", "default"), downloadGB: 2.4, korean: .weak,
                  note: tr("문서·표 OCR 특화. 영어 문서에 강함",
                           "Tuned for document and table OCR. Strong on English documents")),

            // ── qwen3-vl (dedicated vision) ──────────────────────
            .init(tag: "qwen3-vl:2b", family: "qwen3-vl",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 1.9, korean: .benchmarked,
                  note: tr("전용 비전 모델 중 최소",
                           "Smallest of the dedicated vision models")),
            .init(tag: "qwen3-vl:4b", family: "qwen3-vl",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 3.3, korean: .benchmarked,
                  note: tr("메모리가 넉넉하지 않은 맥북의 현실적인 기본값",
                           "The realistic default on a memory-constrained MacBook")),
            .init(tag: "qwen3-vl:4b-instruct-q8_0", family: "qwen3-vl",
                  quant: "Q8", downloadGB: 5.1, korean: .benchmarked,
                  note: tr("4b를 더 높은 정밀도로. 같은 크기의 8b Q4와 비교해 볼 것",
                           "4b at higher precision. Worth comparing against 8b Q4 at the same size")),
            .init(tag: "qwen3-vl:8b", family: "qwen3-vl",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 6.1, korean: .benchmarked,
                  note: tr("KMMMU 한국어 멀티모달 벤치마크에서 Qwen3-VL 32B가 35.65%로 Gemma-3-27B(23.78%)를 크게 앞섬. 이 8b는 그 계열의 경량판",
                           "On the KMMMU Korean multimodal benchmark, Qwen3-VL 32B scores 35.65% against Gemma-3-27B's 23.78%. This 8b is the light build of that family")),
            .init(tag: "qwen3-vl:8b-instruct-q8_0", family: "qwen3-vl",
                  quant: "Q8", downloadGB: 9.8, korean: .benchmarked,
                  note: tr("8b 고정밀", "8b at high precision")),
            .init(tag: "qwen3-vl:30b", family: "qwen3-vl",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 20, korean: .benchmarked,
                  note: tr("MoE(30B-A3B). 활성 파라미터는 적지만 전체 가중치가 모두 상주함",
                           "MoE (30B-A3B). Few active parameters, but every weight stays resident")),

            // ── gemma ────────────────────────────────────────────
            .init(tag: "gemma3:4b", family: "gemma3",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 3.3, korean: .untested,
                  note: tr("다국어 폭이 넓음", "Broad multilingual coverage")),
            .init(tag: "gemma3:12b", family: "gemma3",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 8.1, korean: .untested,
                  note: tr("중형 균형점", "The mid-size balance point")),
            .init(tag: "gemma3:12b-it-qat", family: "gemma3",
                  quant: "QAT", downloadGB: 8.9, korean: .untested,
                  note: tr("양자화 인지 학습(QAT). 같은 크기대에서 품질 손실이 가장 적음",
                           "Quantization-aware training. Least quality loss in its size class")),
            .init(tag: "gemma3:12b-it-q8_0", family: "gemma3",
                  quant: "Q8", downloadGB: 13, korean: .untested,
                  note: tr("12b 고정밀", "12b at high precision")),
            .init(tag: "gemma3:27b", family: "gemma3",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 17, korean: .untested,
                  note: tr("대형. KMMMU 한국어 벤치마크에서 27B가 23.78%로 같은 급 Qwen3-VL보다 낮음",
                           "Large. Scores 23.78% on KMMMU Korean, below Qwen3-VL of the same class")),
            .init(tag: "gemma3:27b-it-qat", family: "gemma3",
                  quant: "QAT", downloadGB: 18, korean: .untested,
                  note: tr("27b 양자화 인지 학습 빌드", "27b quantization-aware build")),
            .init(tag: "gemma4:12b", family: "gemma4",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 7.6, korean: .untested,
                  note: tr("Gemma 4 중형", "Gemma 4, mid size")),
            .init(tag: "gemma4:26b", family: "gemma4",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 18, korean: .untested,
                  note: tr("Gemma 4 대형", "Gemma 4, large")),

            // ── others ───────────────────────────────────────────
            .init(tag: "minicpm-v:8b", family: "minicpm-v",
                  quant: tr("기본", "default"), downloadGB: 5.5, korean: .untested,
                  note: tr("크기 대비 OCR이 강함", "Unusually strong OCR for its size")),
            .init(tag: "qwen2.5vl:7b", family: "qwen2.5vl",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 6.0, korean: .untested,
                  note: tr("이전 세대지만 안정적", "Previous generation, but dependable")),
            .init(tag: "llama3.2-vision:11b", family: "llama3.2-vision",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 7.8, korean: .weak,
                  note: tr("공식 지원 언어에 한국어가 없음",
                           "Korean is absent from the officially supported languages")),

            // ── qwen3.5 ──────────────────────────────────────────
            .init(tag: "qwen3.5:2b", family: "qwen3.5",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 2.7, korean: .untested,
                  note: tr("소형", "Small")),
            .init(tag: "qwen3.5:4b", family: "qwen3.5",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 3.4, korean: .untested,
                  note: tr("경량", "Light")),
            .init(tag: "qwen3.5:9b", family: "qwen3.5",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 6.6, korean: .measured,
                  note: tr("큰 글씨 OCR은 27b와 동일하게 정확하고 2~4배 빠름. 조밀한 UI에서는 항목을 누락함",
                           "Matches 27b on large-type OCR at 2-4x the speed. Drops items in dense UI")),
            .init(tag: "qwen3.5:9b-mlx", family: "qwen3.5",
                  quant: "MLX", downloadGB: 8.9, korean: .untested,
                  note: tr("Apple MLX 빌드. Apple Silicon 전용 포맷",
                           "Apple MLX build. Apple silicon only")),
            .init(tag: "qwen3.5:9b-q8_0", family: "qwen3.5",
                  quant: "Q8", downloadGB: 11, korean: .untested,
                  note: tr("9b 고정밀", "9b at high precision")),
            .init(tag: "qwen3.5:27b-int4", family: "qwen3.5",
                  quant: "INT4", downloadGB: 16, korean: .untested,
                  note: tr("27b를 INT4로. 기본 Q4보다 1GB 작음",
                           "27b in INT4. One gigabyte smaller than the default Q4")),
            .init(tag: "qwen3.5:27b", family: "qwen3.5",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 17, korean: .untested,
                  note: tr("27b 기본", "27b, default quantization")),
            .init(tag: "qwen3.5:27b-mlx", family: "qwen3.5",
                  quant: "MLX", downloadGB: 20, korean: .untested,
                  note: tr("27b Apple MLX 빌드", "27b Apple MLX build")),

            // ── qwen3.6 ──────────────────────────────────────────
            .init(tag: "qwen3.6:27b", family: "qwen3.6",
                  quant: tr("Q4 기본", "Q4 default"), downloadGB: 17, korean: .measured,
                  note: tr("조밀한 UI 스크린샷에서도 누락 없이 추출. 실측 15 tok/s",
                           "Reads dense UI screenshots without dropping items. Measured at 15 tok/s")),
            .init(tag: "qwen3.6:27b-mlx", family: "qwen3.6",
                  quant: "MLX", downloadGB: 20, korean: .untested,
                  note: tr("Apple MLX 빌드", "Apple MLX build")),
            .init(tag: "qwen3.6:27b-nvfp4", family: "qwen3.6",
                  quant: "NVFP4", downloadGB: 20, korean: .untested,
                  note: tr("NVFP4 양자화", "NVFP4 quantization")),
            .init(tag: "qwen3.6:35b-mlx", family: "qwen3.6",
                  quant: "MLX", downloadGB: 22, korean: .untested,
                  note: tr("35B MoE Apple MLX 빌드", "35B MoE, Apple MLX build")),
        ]
    }

    static var families: [String] {
        var seen = Set<String>()
        return all.compactMap { seen.insert($0.family).inserted ? $0.family : nil }
    }

    static func variants(of family: String) -> [CatalogModel] {
        all.filter { $0.family == family }.sorted { $0.downloadGB < $1.downloadGB }
    }

    static func entry(for tag: String) -> CatalogModel? {
        all.first { $0.tag == tag }
    }

    /// What to preselect on a machine that has no config yet.
    ///
    /// Preference order matters more than raw size: never propose a 17 GB
    /// download to someone who already has a perfectly good vision model on
    /// disk, and prefer models whose Korean output was actually checked.
    static func suggestedDefault(memoryGB: Double, installed: [String] = []) -> String {
        let usable = all
            .filter { $0.korean.isUsableForKorean && $0.fits(memoryGB: memoryGB) }
            .sorted { $0.downloadGB < $1.downloadGB }
        let installedSet = Set(installed)

        if let hit = usable.last(where: { installedSet.contains($0.tag) && $0.korean == .measured }) {
            return hit.tag
        }
        if let hit = usable.last(where: { installedSet.contains($0.tag) }) {
            return hit.tag
        }
        if let hit = usable.last(where: { $0.korean == .measured }) {
            return hit.tag
        }
        return usable.last?.tag ?? "qwen3-vl:4b"
    }

    static func sizeWarning(for tag: String, memoryGB: Double) -> String? {
        guard let entry = entry(for: tag) else { return nil }
        let needed = Fmt.memory(entry.neededGB)
        let have = Fmt.memory(memoryGB)
        if entry.isTight(memoryGB: memoryGB) {
            return tr(
                "이 모델은 약 \(needed)가 상주합니다. 메모리 \(have) 머신에서는 여유가 거의 없어 다른 앱을 많이 띄우면 느려질 수 있습니다.",
                "This model holds about \(needed) resident. On a \(have) machine that leaves little headroom, so it may slow down with many other apps open.")
        }
        if !entry.fits(memoryGB: memoryGB) {
            return tr(
                "이 모델은 약 \(needed)가 상주해야 하는데 이 맥의 메모리는 \(have)입니다. 스왑이 발생해 매우 느려질 수 있습니다.",
                "This model needs about \(needed) resident but this Mac has \(have). It will swap and run very slowly.")
        }
        return nil
    }
}
