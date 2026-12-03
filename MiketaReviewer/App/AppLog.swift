import Foundation

/// アプリのログの共通の値（設計書 9 章）。
enum AppLog {
    /// `os.Logger` のサブシステム。バンドル ID を使う
    static let subsystem = Bundle.main.bundleIdentifier ?? "MiketaReviewer"
}
