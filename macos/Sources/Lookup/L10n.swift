import Foundation

/// Looks up a localized string in `Bundle.main` (`en.lproj` / `vi.lproj`).
/// Falls back to the English default when running unbundled (e.g. from `.build/`).
func L(_ key: String, _ fallback: String) -> String {
    NSLocalizedString(key, tableName: nil, bundle: .main, value: fallback, comment: "")
}

func L(_ key: String, _ fallback: String, _ args: CVarArg...) -> String {
    let format = NSLocalizedString(key, tableName: nil, bundle: .main, value: fallback, comment: "")
    return String(format: format, locale: .current, arguments: args)
}
