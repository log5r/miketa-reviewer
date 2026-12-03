import Foundation
import WorkspaceKit

/// タブの中身から、何をどう見せるかを決める（設計書 8.1 の「エディタの画面」）。
///
/// 見せ方の分岐はここの 1 か所にまとめる。読めないテキスト（`.undecodable`）の見せ方は開発者に確認中
/// （計画 8.3 の G1）で、暫定でバイナリの案内と同じ画面に専用の文言を出す。決まったらここだけを変える。
enum DocumentPresentation: Equatable {
    /// 読んでいる（まだ読んでいないタブを含む）
    case loading
    /// エディタ
    case editor
    /// 案内（バイナリ、読めないテキスト、開けなかった）
    case notice(FileNotice)

    init(content: OpenDocumentContent, name: String) {
        switch content {
        case .notLoaded, .loading:
            self = .loading
        case .text:
            self = .editor
        case .binary:
            self = .notice(FileNotice(
                kind: .binary,
                title: name,
                message: String(localized: "This file can’t be shown because it isn’t a text file.", comment: "Shown in a tab instead of the editor when the file is binary"),
                offersFileActions: true
            ))
        case .undecodable:
            // G1 の暫定: バイナリと同じ画面で、テキストとして読めないことが伝わる文言にする。編集はさせない
            self = .notice(FileNotice(
                kind: .undecodable,
                title: name,
                message: String(localized: "This file can’t be shown because it uses a text encoding that isn’t supported.", comment: "Shown in a tab instead of the editor when the file can't be decoded with any supported text encoding"),
                offersFileActions: true
            ))
        case .failed(let error):
            let content = ErrorPresenter.content(forOpening: name, error: error)
            self = .notice(FileNotice(kind: .failed, title: content.message, message: content.informativeText, offersFileActions: false))
        }
    }
}

/// エディタの代わりに出す案内の内容
struct FileNotice: Equatable {
    enum Kind: Equatable {
        case binary
        case undecodable
        case failed

        /// UI テストで案内を探すための識別子（NFR-09）
        var accessibilityIdentifier: String {
            switch self {
            case .binary: "binary-file-notice"
            case .undecodable: "undecodable-file-notice"
            case .failed: "open-failure-notice"
            }
        }
    }

    var kind: Kind
    /// 見出し
    var title: String
    /// 説明
    var message: String
    /// 「クイックルック」と「デフォルトのアプリで開く」を出すか（仕様 ED-06）
    var offersFileActions: Bool
}

/// 改行コードの混在のバナーの文言（仕様 ED-05、計画 8 章 D1）
enum LineEndingBannerText {
    /// 例: 「このファイルでは改行コードが混在しています（LF 120、CRLF 3）。改行コードはそのまま保たれ、新しい改行には LF が使われます。」
    static func message(for statistics: LineEndingStatistics, newLineEnding: LineEnding) -> String {
        let counts = LineEnding.allCases
            .filter { statistics.count(of: $0) > 0 }
            .map { "\(name(of: $0)) \(statistics.count(of: $0).formatted())" }
            .formatted(.list(type: .and, width: .narrow))
        return String(
            localized: "This file has mixed line endings (\(counts)). Existing line endings are kept as they are, and new lines use \(name(of: newLineEnding)).",
            comment: "Banner shown above the editor when the file has mixed line endings. The first argument lists the line endings and their counts, such as “LF 120, CRLF 3”. The second is the line ending used for new lines, such as “LF”"
        )
    }

    /// 改行コードの名前（翻訳しない）
    static func name(of ending: LineEnding) -> String {
        switch ending {
        case .lf: "LF"
        case .crlf: "CRLF"
        case .cr: "CR"
        }
    }
}
