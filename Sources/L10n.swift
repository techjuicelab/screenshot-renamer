import Foundation

// Two-language UI with the pair written at the call site: `tr("실행", "Run")`.
//
// The alternative — key lookups against .strings files — buys nothing here and
// costs the one thing that matters in a single-window app: seeing both wordings
// next to the code that shows them. Keys drift silently from their usage; a pair
// on one line cannot.
//
// The rule that makes this safe: **never store a translated string.** Anything
// captured in a `static let` freezes the language at first access and then lies
// after the user switches. Every `tr` call below is reached through a computed
// property or evaluated inside a view body, so switching language re-renders
// into the new wording immediately.

enum Language: String, CaseIterable, Identifiable {
    case system
    case korean = "ko"
    case english = "en"

    var id: String { rawValue }

    /// What `tr` actually resolves to for this setting.
    var resolved: Language {
        guard self == .system else { return self }
        let preferred = Locale.preferredLanguages.first ?? "en"
        return preferred.hasPrefix("ko") ? .korean : .english
    }

    /// Shown in the language picker, each in its own language so it is
    /// recognizable even when the UI is currently in the other one.
    var label: String {
        switch self {
        case .system: return tr("시스템 설정", "Match system")
        case .korean: return "한국어"
        case .english: return "English"
        }
    }
}

/// Current effective language. Read from views on every render, written only
/// from the main actor by `LanguageStore`.
nonisolated(unsafe) var activeLanguage: Language = Language.system.resolved

func tr(_ korean: String, _ english: String) -> String {
    activeLanguage == .korean ? korean : english
}

/// Persistence for the language preference. The published property that drives
/// redraws lives on `AppState`, so every view that already observes app state
/// re-renders on a switch without a second environment object to thread through.
enum LanguagePreference {
    private static let defaultsKey = "appLanguage"

    static func load() -> Language {
        Language(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system
    }

    static func save(_ language: Language) {
        UserDefaults.standard.set(language.rawValue, forKey: defaultsKey)
    }
}

// MARK: - Formatting

enum Fmt {
    /// "6.6GB" / "17GB" — one decimal only where it carries information.
    static func gigabytes(_ value: Double) -> String {
        value < 10
            ? String(format: "%.1fGB", value)
            : String(format: "%.0fGB", value.rounded())
    }

    static func memory(_ value: Double) -> String {
        String(format: "%.0fGB", value.rounded())
    }

    /// "8초" / "2분 30초" / "2시간 6분" — one unit of precision, never two decimals.
    static func duration(seconds: Double) -> String {
        if seconds < 60 {
            return tr("\(Int(seconds.rounded()))초", "\(Int(seconds.rounded()))s")
        }
        if seconds < 3600 {
            let minutes = Int(seconds / 60)
            return tr("\(minutes)분", "\(minutes) min")
        }
        let hours = Int(seconds / 3600)
        let minutes = Int((seconds - Double(hours) * 3600) / 60)
        if minutes == 0 { return tr("\(hours)시간", "\(hours) hr") }
        return tr("\(hours)시간 \(minutes)분", "\(hours) hr \(minutes) min")
    }

    /// Per-screenshot pace. Sub-ten values get a decimal because the difference
    /// between 8 and 8.4 seconds is 200 screenshots' worth of waiting.
    static func pace(seconds: Double) -> String {
        let value = seconds < 10
            ? String(format: "%.1f", seconds)
            : String(Int(seconds.rounded()))
        return tr("\(value)초/장", "\(value)s each")
    }

    static func remaining(hours: Double) -> String {
        if hours < 1 {
            let minutes = max(1, Int((hours * 60).rounded()))
            return tr("남은 시간 약 \(minutes)분", "About \(minutes) min left")
        }
        let text = String(format: "%.1f", hours)
        return tr("남은 시간 약 \(text)시간", "About \(text) hr left")
    }

    /// Grouped so five-figure counts stay readable at a glance.
    static func count(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: activeLanguage == .korean ? "ko_KR" : "en_US")
        return formatter.string(from: date)
    }
}
