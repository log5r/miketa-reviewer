import DiffCore
import Foundation
import GitKit

/// ガターの変更マーカー（仕様 ED-07）が比べる相手（設計 8.1 の「ガターの変更マーカー」。計画 2 の K9）。
///
/// 相手は HEAD の内容（作業ツリーの形）で、コミットとパスで決まる。同じ値なら内容も同じなので、読み直さない
public struct ChangeMarkerBase: Sendable, Hashable {
    /// HEAD のコミット。最初のコミットの前は nil で、相手は空になる（git を呼ばない）
    public var commit: ObjectID?
    /// HEAD で読むパス。ステージした名前変更では元のパス
    public var path: RepoPath

    public init(commit: ObjectID?, path: RepoPath) {
        self.commit = commit
        self.path = path
    }

    /// 読み込んだリポジトリの、ワークスペースのパス `path` の相手。未追跡と無視したファイル（無視・未追跡の
    /// ディレクトリの配下を含む）は印を出さないので nil（K9）
    public static func make(for path: WorkspacePath, snapshot: RepositorySnapshot) -> ChangeMarkerBase? {
        guard !path.isRoot else { return nil }
        let repoPath = snapshot.mapping.repoPath(for: path)
        var base = ChangeMarkerBase(commit: snapshot.status.branch.commit, path: repoPath)
        for entry in snapshot.status.entries {
            switch entry {
            case .untracked(let entryPath), .ignored(let entryPath):
                if entryPath == repoPath {
                    return nil
                }
                if entryPath.bytes.last == UInt8(ascii: "/"), repoPath.bytes.starts(with: entryPath.bytes) {
                    return nil
                }
            case .tracked(let change) where change.path == repoPath:
                if let original = DiffTabComputer.renamedFrom(change, comparison: .workingTreeToHead) {
                    base.path = original
                }
            case .tracked, .conflict:
                break
            }
        }
        return base
    }
}

/// 変更マーカーの相手を決めて読む口（設計 8.1）。`RepositoryModel` が実装する。
///
/// `changeMarkerBase(for:)` は状態だけから決め、git を呼ばない。信頼済みで読み込み済みのときだけ値を返すので、
/// 制限モード、リポジトリでないフォルダ、読み込み前では印を出さず、git も実行しない（仕様 WS-07）
@MainActor
public protocol ChangeMarkerBaseProviding: AnyObject {
    /// 印を出すときの相手。出さないとき（読み込み済みでない、未追跡、無視）は nil。`Observations` で購読できる
    func changeMarkerBase(for path: WorkspacePath) -> ChangeMarkerBase?
    /// 相手の内容（作業ツリーの形）。HEAD にないパス（ステージした新しいファイル）と最初のコミットの前は nil（空）
    func readChangeMarkerBase(_ base: ChangeMarkerBase) async throws -> Data?
}

extension RepositoryModel: ChangeMarkerBaseProviding {
    public func changeMarkerBase(for path: WorkspacePath) -> ChangeMarkerBase? {
        guard case .loaded(let snapshot) = state else { return nil }
        return ChangeMarkerBase.make(for: path, snapshot: snapshot)
    }

    public func readChangeMarkerBase(_ base: ChangeMarkerBase) async throws -> Data? {
        guard let commit = base.commit else { return nil }
        // 読む間に HEAD が動いても、決めたコミットの内容を読む
        return try await readBlob(.revision(commit.hex), path: base.path, form: .workingTree)
    }
}

/// 復号した相手の内容（設計 8.1）
public struct ChangeMarkerBaseText: Sendable {
    /// 復号した内容。改行コードは作業ツリーの形のまま
    public let text: String
    /// `text` の行頭の表。「元に戻す」で入れる行を取り出す
    public let lineIndex: LineIndex
    /// 比べるテキスト（`text` の UTF-8）
    public let diffText: DiffText

    public init(_ text: String) {
        self.text = text
        lineIndex = LineIndex(text)
        diffText = DiffText(text)
    }

    /// 読んだ内容を復号する。nil は空の内容。バイナリ、復号できない内容、閾値（ED-15 の暫定値。差分のタブと同じ）を
    /// 超える内容は印を出さないので nil。メインアクターの外で動く
    /// - Throws: キャンセルされたら `CancellationError`
    @concurrent
    public static func decode(_ data: Data?) async throws -> ChangeMarkerBaseText? {
        guard let data, !data.isEmpty else { return ChangeMarkerBaseText("") }
        guard data.count <= DiffTabComputer.maximumByteCount,
              case .text(let decoded) = try await TextFileDecoder.decode(data),
              decoded.lineIndex.lineCount <= DiffTabComputer.maximumLineCount
        else { return nil }
        try Task.checkCancellation()
        return ChangeMarkerBaseText(decoded.text)
    }
}

/// 相手（HEAD）とエディタのバッファの比較（仕様 ED-07。設計 8.1）。旧側が相手、新側がバッファ
public struct ChangeMarkerComparison: Sendable {
    public let base: ChangeMarkerBaseText
    /// 比べたときのバッファ
    public let current: DiffText
    public let lines: LineDiff
    /// 変更ごとの印
    public let markers: [ChangeMarker]

    public init(base: ChangeMarkerBaseText, current: DiffText, lines: LineDiff) {
        self.base = base
        self.current = current
        self.lines = lines
        markers = ChangeMarkers.markers(for: lines)
    }

    /// 差分ビューの部品に渡す差分
    public var fileDiff: FileDiff {
        FileDiff(old: base.diffText, new: current, lines: lines)
    }

    /// バッファが閾値（ED-15 の暫定値。差分のタブと同じ）を超えるか。超えたら印を出さない
    public static func exceedsLimits(utf16Length: Int, lineCount: Int) -> Bool {
        // UTF-16 の 1 単位は UTF-8 で 3 バイトまで。大きさは UTF-16 の長さで見積もる（厳密には測らない）
        utf16Length > DiffTabComputer.maximumByteCount || lineCount > DiffTabComputer.maximumLineCount
    }

    /// 相手とバッファの本文 `current` を比べる。メインアクターの外で動く
    /// - Throws: キャンセルされたら `CancellationError`。時間切れは投げずに近似の結果（ファイル全体が 1 つの変更）を返す
    @concurrent
    public static func compare(
        base: ChangeMarkerBaseText, current: String, options: LineDiffOptions = .init()
    ) async throws -> ChangeMarkerComparison {
        let currentText = DiffText(current)
        try Task.checkCancellation()
        let lines = try await LineDiffer.diff(from: base.diffText, to: currentText, options: options)
        return ChangeMarkerComparison(base: base, current: currentText, lines: lines)
    }

    /// 変更 `index` を元に戻す編集（仕様 ED-07 の「元に戻す」）。
    ///
    /// バッファの変更の行（改行を含む）を、相手の行（改行を含む）に置き換える。改行コードは相手の行のまま入れ、
    /// 正規化しない（ED-05）。末尾の改行の有無も相手に戻る。
    /// - Parameter lineIndex: 比べたときのバッファの行頭の表（`TextDocument.lineIndex`。版が同じであること）
    /// - Returns: 置き換えるバッファの範囲（UTF-16）と、入れる文字列
    public func revertEdit(forChange index: Int, lineIndex: LineIndex) -> (range: Range<Int>, replacement: String) {
        let change = lines.changes[index]
        let range = Self.utf16Range(ofLines: change.new, in: lineIndex)
        let baseRange = Self.utf16Range(ofLines: change.old, in: base.lineIndex)
        let replacement = (base.text as NSString).substring(with: NSRange(baseRange))
        return (range, replacement)
    }

    /// 行 `lines`（改行を含む）の UTF-16 の範囲。`DiffText` は末尾の改行の後に空の行を作らないので、
    /// 行の数の位置は本文の末尾になる
    static func utf16Range(ofLines lines: Range<Int>, in lineIndex: LineIndex) -> Range<Int> {
        func start(_ line: Int) -> Int {
            line < lineIndex.lineCount ? lineIndex.lineStart(line) : lineIndex.utf16Length
        }
        return start(lines.lowerBound)..<start(lines.upperBound)
    }
}
