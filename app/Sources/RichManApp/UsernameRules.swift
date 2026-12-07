import Foundation

/// Username rules shared with the relay (`normalize_username` in
/// `server/relay.py`): 5-32 characters, ASCII letters/digits and '.', with no
/// leading, trailing or doubled dot. The relay rejects anything else and also
/// refuses reserved handles, so the two sides cannot drift silently.
enum UsernameRules {
    static let minLength = 5
    static let maxLength = 32
    static let reserved: Set<String> = [
        "tenki", "support", "admin", "administrator", "official", "help",
        "security", "staff", "system", "root", "moderator", "abuse",
        "postmaster",
    ]

    enum Problem: LocalizedError, Equatable {
        case tooShort
        case tooLong
        case invalidCharacters
        case dotPlacement
        case reserved

        var errorDescription: String? {
            switch self {
            case .tooShort:
                return "\(UsernameRules.minLength)文字以上で入力してください。"
            case .tooLong:
                return "\(UsernameRules.maxLength)文字以内で入力してください。"
            case .invalidCharacters:
                return "半角英数字とドット（.）だけが使えます。"
            case .dotPlacement:
                return "ドットは先頭・末尾・連続では使えません。"
            case .reserved:
                return "このIDは予約されています。別のIDを選んでください。"
            }
        }
    }

    /// A handle may be changed at most once every seven days. The relay
    /// enforces the same window, so a reinstall cannot bypass it.
    static let changeInterval: TimeInterval = 7 * 24 * 3600

    enum ChangeProblem: LocalizedError, Equatable {
        case tooSoon(days: Int)

        var errorDescription: String? {
            switch self {
            case .tooSoon(let days):
                return "ユーザーIDの変更は7日に1回までです。あと\(days)日で変更できます。"
            }
        }
    }

    /// Trims whitespace, drops a leading "@" and lowercases. The relay stores
    /// the lowercased form, so "@Swez" and "@swez" are the same handle.
    static func normalize(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("@") { value.removeFirst() }
        return value.lowercased()
    }

    static func validate(_ raw: String) -> Problem? {
        let name = normalize(raw)
        if name.count < minLength { return .tooShort }
        if name.count > maxLength { return .tooLong }
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789."
        )
        if name.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            return .invalidCharacters
        }
        if name.hasPrefix(".") || name.hasSuffix(".") || name.contains("..") {
            return .dotPlacement
        }
        if reserved.contains(name) { return .reserved }
        return nil
    }
}
