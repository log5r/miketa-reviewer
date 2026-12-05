import CryptoKit
import DiffCore
import Foundation
import GitKit
import Observation

/// タブの種類（設計 2.5 の「差分のタブ」。計画 2 の L7）
public enum OpenDocumentKind: Sendable, Hashable {
    /// エディタのタブ
    case file
    /// 差分のタブ。比較対象は `OpenDocument.diff` が持つ
    case diff
    /// ディスクとの比較のタブ（T51。仕様 DF-19 の未保存のバッファ対ディスク）。旧側がディスク、新側がエディタのバッファ。
    /// 中身は `OpenDocument.diff` が持ち、比較対象は nil
    case diskComparison
    /// 編集の提案のタブ（T68。仕様 AG-07）。旧側がディスク、新側が提案を当てた内容。提案は `OpenDocument.proposal`、
    /// 中身は `OpenDocument.diff` が持ち、比較対象は nil
    case proposal
    /// ターンの差分のタブ（T70。仕様 AG-13、DF-19）。旧側と新側はエージェントのターンのスナップショット。比べるものは
    /// `OpenDocument.turnChange`、中身は `OpenDocument.diff` が持ち、比較対象は nil
    case turnChange

    /// 差分を出すタブ（Git の差分、ディスクとの比較、編集の提案）か
    public var showsDiff: Bool {
        self != .file
    }
}

/// 差分のタブが指すファイル（T55。設計 2.5 の「差分のタブ」）。差分のタブはこれごとに 1 つ
public enum DiffTabLocation: Sendable, Hashable {
    /// ワークスペースの中
    case workspace(WorkspacePath)
    /// ワークスペースの外（サブフォルダを開いたとき。計画 2 の K6）。UTF-8 として読めるパスだけ（保存の形で表せるもの）
    case outsideWorkspace(RepoPath)

    /// ファイルの名前（パスの最後の要素）
    public var name: String {
        switch self {
        case .workspace(let path): path.name
        case .outsideWorkspace(let path): Self.name(of: path)
        }
    }

    /// リポジトリのパスの最後の要素
    static func name(of path: RepoPath) -> String {
        path.string.split(separator: "/").last.map(String.init) ?? path.string
    }
}

/// 差分の比較対象（仕様 DF-13、設計 2.5）。旧側と新側の組
public enum DiffComparison: String, Codable, Sendable, Hashable, CaseIterable {
    /// 旧 = インデックス（作業ツリーの形）、新 = ディスク
    case workingTreeToIndex
    /// 旧 = HEAD（生の blob）、新 = インデックス（生の blob）
    case indexToHead
    /// 旧 = HEAD（作業ツリーの形）、新 = ディスク
    case workingTreeToHead

    /// 「変更」ナビゲータから開くときの既定（計画 2 の K5）。未追跡はインデックスに項目がないので、旧側が空になる
    public static func `default`(for group: ChangeGroup) -> DiffComparison {
        switch group {
        case .unstaged, .untracked: .workingTreeToIndex
        case .staged: .indexToHead
        case .conflicted: .workingTreeToHead
        }
    }

    /// 新側が作業ツリー（ディスク）か
    public var includesWorkingTree: Bool {
        self != .indexToHead
    }

    /// 旧側の出どころ
    var oldSource: BlobSource {
        self == .workingTreeToIndex ? .index : .head
    }

    /// blob を読む形。作業ツリーと比べるときは作業ツリーの形にする
    var blobForm: BlobForm {
        includesWorkingTree ? .workingTree : .stored
    }
}

/// 差分のタブの中身（設計 2.5）
public enum DiffDocumentContent: Sendable {
    /// まだ計算していない（選ばれたときに計算する）
    case notLoaded
    /// 初めての計算の最中。計算し直しの間は、前の `.loaded` のまま
    case loading
    case loaded(DiffTabContent)
    /// 読めなかった（リポジトリが読み込み済みでない、git の失敗など）
    case failed(any Error)
}

/// 差分のタブの状態（設計 2.5）。`OpenDocument.diff` が持つ
@MainActor
@Observable
public final class DiffDocument {
    /// Git の比較対象。ディスクとの比較のタブ（T51）では nil
    public internal(set) var comparison: DiffComparison?
    public internal(set) var content: DiffDocumentContent = .notLoaded
    /// 閾値を超えたファイルで「差分を表示」を押した（計画 2 の K10）
    public internal(set) var allowsLargeFile = false
    /// 計算の世代。古い結果を捨てる
    @ObservationIgnored public private(set) var generation: UInt64 = 0

    init(comparison: DiffComparison?) {
        self.comparison = comparison
    }

    /// 計算できた内容
    public var loadedContent: DiffTabContent? {
        if case .loaded(let content) = content { content } else { nil }
    }

    /// 計算を始める（`DiffLoading` の実装が呼ぶ）。世代を進め、まだ内容がなければ計算中にする
    /// （計算し直しの間は前の内容のまま）。返した世代を `deliver(_:generation:)` に渡す
    public func beginLoading() -> UInt64 {
        generation &+= 1
        if loadedContent == nil {
            content = .loading
        }
        return generation
    }

    /// 計算の結果を写す。`generation` が今の世代でなければ（後から計算し直した、止めた）捨てる。写したら true
    @discardableResult
    public func deliver(_ content: DiffDocumentContent, generation: UInt64) -> Bool {
        guard generation == self.generation else { return false }
        self.content = content
        return true
    }

    /// 計算を止めた。遅れて届いた結果を捨てる
    public func cancelLoading() {
        generation &+= 1
    }

    /// まだ計算していない
    var isNotLoaded: Bool {
        if case .notLoaded = content { true } else { false }
    }
}

/// 差分のタブの計算を受け持つ（設計 2.5）。`WorkspaceSession` が `OpenDocuments.diffLoader` に入る
@MainActor
public protocol DiffLoading: AnyObject {
    /// 計算を始める（やり直す）。前の計算は止める
    func loadDiff(of document: OpenDocument)
    /// 計算を止める（タブを閉じた）
    func cancelDiff(of document: OpenDocument)
}

/// 差分の計算の結果（設計 2.5。仕様 DF-17）
public struct DiffTabContent: Sendable {
    public var body: DiffTabBody
    /// 見出しの下に並べる注記
    public var notes: [DiffNote]
    /// 選んだ変更の操作の前提（T46）。テキストの差分で、状態の項目（追跡中か未追跡）があるときだけ
    public var editBasis: DiffEditBasis?

    public init(body: DiffTabBody, notes: [DiffNote] = [], editBasis: DiffEditBasis? = nil) {
        self.body = body
        self.notes = notes
        self.editBasis = editBasis
    }
}

/// 差分の本体（仕様 DF-17）
public enum DiffTabBody: Sendable {
    case text(TextDiff)
    /// 両側が同じ（変更なし）
    case identical
    /// どちらかがバイナリか、どのエンコーディングでも復号できない。テキストの差分を出さない
    case binary(oldSize: Int?, newSize: Int?)
    /// 閾値を超えた。「差分を表示」で計算する（計画 2 の K10）
    case tooLarge(oldSize: Int?, newSize: Int?)
    /// サブモジュールのポインタ。作業ツリーのコミットは読まない（`workingTreeChanged` だけを示す）
    case submodule(old: ObjectID?, new: ObjectID?, workingTreeChanged: Bool)
}

/// テキストの差分と、表示用の行
public struct TextDiff: Sendable {
    public var diff: FileDiff
    /// 旧側の行（改行を除いて復号した文字列）。数は `diff.old.lineCount` と同じ
    public var oldLines: [String]
    public var newLines: [String]

    public init(diff: FileDiff, oldLines: [String], newLines: [String]) {
        self.diff = diff
        self.oldLines = oldLines
        self.newLines = newLines
    }
}

/// 差分の注記（仕様 DF-17）。この順に並べる
public enum DiffNote: Sendable, Hashable {
    case renamed(from: RepoPath, similarity: Int?)
    case modeChanged(old: FileMode, new: FileMode)
    case encodingDiffers(old: TextFormat, new: TextFormat)
    case lineEndingDiffers(old: LineEnding, new: LineEnding)
    /// 両側か片側が Git LFS のポインタ。実体は比べない
    case lfsPointer
    /// 時間切れか計算量の上限で打ち切った（近似）
    case approximate
    /// 編集の提案（T68）の置換の前の文字列がファイルに見つからないか一意でなく、置換の前後の文字列同士を比べた
    case proposalFragment
    /// ターンの差分（T73）で、ターンの後にファイルかステージした内容が変わり、採否を作業ツリー対インデックスの操作に読み替えられない
    case reviewUnavailable
}

/// 差分の両側の内容から、差分のタブの中身を作る（設計 2.5。仕様 DF-17）。git とファイルは読まない
public enum DiffTabComputer {
    /// 両側の合計の大きさの閾値（ED-15 の暫定値。約 4MB）
    public static let maximumByteCount = 4 * 1024 * 1024
    /// 両側のどちらかの行の数の閾値（ED-15 の暫定値。10 万行）
    public static let maximumLineCount = 100_000

    public struct Input: Sendable {
        /// 旧側の内容。ない（新規、未追跡）なら nil
        public var old: Data?
        /// 新側の内容。ない（削除）なら nil
        public var new: Data?
        /// 状態の項目。変更のないファイル（状態に出ない）なら nil
        public var entry: StatusEntry?
        public var comparison: DiffComparison
        public var allowsLargeFile: Bool

        public init(old: Data?, new: Data?, entry: StatusEntry?, comparison: DiffComparison, allowsLargeFile: Bool = false) {
            self.old = old
            self.new = new
            self.entry = entry
            self.comparison = comparison
            self.allowsLargeFile = allowsLargeFile
        }
    }

    /// 差分を計算する。メインアクターの外で動く
    /// - Throws: キャンセルされたら `CancellationError`
    @concurrent
    public static func compute(_ input: Input, options: LineDiffOptions = .init()) async throws -> DiffTabContent {
        var notes = headerNotes(entry: input.entry, comparison: input.comparison)
        if let submodule = submoduleBody(entry: input.entry, comparison: input.comparison) {
            return DiffTabContent(body: submodule, notes: notes)
        }
        let oldSize = input.old?.count
        let newSize = input.new?.count
        if !input.allowsLargeFile, (oldSize ?? 0) + (newSize ?? 0) > maximumByteCount {
            return DiffTabContent(body: .tooLarge(oldSize: oldSize, newSize: newSize), notes: notes)
        }
        if (input.old ?? Data()) == (input.new ?? Data()) {
            return DiffTabContent(body: .identical, notes: notes)
        }
        guard var old = try await side(input.old), var new = try await side(input.new) else {
            return DiffTabContent(body: .binary(oldSize: oldSize, newSize: newSize), notes: notes)
        }
        // 内容がない側は、もう片側の改行の単位にそろえる（ステージと破棄の `IndexEdit` が両側の単位をそろえて求めるため）
        if old.text.bytes.isEmpty {
            old.text = DiffText(bytes: [], unit: new.text.unit)
        } else if new.text.bytes.isEmpty {
            new.text = DiffText(bytes: [], unit: old.text.unit)
        }
        if !input.allowsLargeFile, max(old.text.lineCount, new.text.lineCount) > maximumLineCount {
            return DiffTabContent(body: .tooLarge(oldSize: oldSize, newSize: newSize), notes: notes)
        }
        if let oldFormat = old.format, let newFormat = new.format, oldFormat != newFormat {
            notes.append(.encodingDiffers(old: oldFormat, new: newFormat))
        }
        if let oldEnding = old.lineEnding, let newEnding = new.lineEnding, oldEnding != newEnding {
            notes.append(.lineEndingDiffers(old: oldEnding, new: newEnding))
        }
        if [input.old, input.new].contains(where: { $0.flatMap { GitParser.lfsPointer($0) } != nil }) {
            notes.append(.lfsPointer)
        }
        let lines = try await LineDiffer.diff(from: old.text, to: new.text, options: options)
        if lines.approximation != nil {
            notes.append(.approximate)
        }
        let diff = TextDiff(diff: FileDiff(old: old.text, new: new.text, lines: lines), oldLines: old.lines, newLines: new.lines)
        let basis = DiffEditBasis.make(entry: input.entry, comparison: input.comparison, oldExists: input.old != nil, newExists: input.new != nil)
        return DiffTabContent(body: .text(diff), notes: notes, editBasis: basis)
    }

    /// 名前変更とモードの変化の注記
    static func headerNotes(entry: StatusEntry?, comparison: DiffComparison) -> [DiffNote] {
        guard case .tracked(let change) = entry else { return [] }
        var notes: [DiffNote] = []
        if let original = renamedFrom(change, comparison: comparison) {
            notes.append(.renamed(from: original, similarity: change.similarity))
        }
        let (old, new) = modes(of: change, comparison: comparison)
        if old != .none, new != .none, old != new {
            notes.append(.modeChanged(old: old, new: new))
        }
        return notes
    }

    /// 旧側を元のパスで読む名前変更の元。作業ツリー対インデックスでは、未ステージの名前変更のときだけ
    public static func renamedFrom(_ change: TrackedChange, comparison: DiffComparison) -> RepoPath? {
        guard let original = change.originalPath else { return nil }
        let kind = comparison == .workingTreeToIndex ? change.unstaged : change.staged
        return kind == .renamed ? original : nil
    }

    /// Git LFS のポインタの内容（LFS の仕様の文書の形: `version`、`oid sha256:`、`size` の 3 行）。作業ツリーの実体から、
    /// クリーンのフィルタ（`git-lfs`）を実行せずに作る。LFS の保管場所には書かない
    public static func lfsPointer(of payload: Data) -> Data {
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        return Data("version https://git-lfs.github.com/spec/v1\noid sha256:\(digest)\nsize \(payload.count)\n".utf8)
    }

    /// 比べる 2 つのモード
    static func modes(of change: TrackedChange, comparison: DiffComparison) -> (FileMode, FileMode) {
        switch comparison {
        case .workingTreeToIndex: (change.indexMode, change.worktreeMode)
        case .indexToHead: (change.headMode, change.indexMode)
        case .workingTreeToHead: (change.headMode, change.worktreeMode)
        }
    }

    /// サブモジュールのポインタの変化。どちらかの側のモードがサブモジュールのとき
    static func submoduleBody(entry: StatusEntry?, comparison: DiffComparison) -> DiffTabBody? {
        switch entry {
        case .tracked(let change):
            let (oldMode, newMode) = modes(of: change, comparison: comparison)
            guard oldMode == .submodule || newMode == .submodule else { return nil }
            let oldID = comparison == .workingTreeToIndex ? change.indexID : change.headID
            let newID = comparison == .indexToHead ? change.indexID : nil
            let workingTreeChanged = comparison.includesWorkingTree && (change.submodule?.commitChanged ?? false)
            return .submodule(old: oldID.isZero ? nil : oldID, new: newID.flatMap { $0.isZero ? nil : $0 }, workingTreeChanged: workingTreeChanged)
        case .conflict(let conflict) where conflict.submodule != nil:
            return .submodule(old: nil, new: nil, workingTreeChanged: true)
        default:
            return nil
        }
    }

    /// 片側を復号して行に分けたもの
    struct Side {
        var text: DiffText
        var lines: [String]
        /// エンコーディングと BOM。内容がない側は nil
        var format: TextFormat?
        /// 多数派の改行コード。改行がなければ nil
        var lineEnding: LineEnding?
    }

    /// 片側を復号する。バイナリか復号できなければ nil。内容がない側は空のテキストにする
    static func side(_ data: Data?) async throws -> Side? {
        guard let data, !data.isEmpty else {
            return Side(text: DiffText(bytes: []), lines: [], format: nil, lineEnding: nil)
        }
        guard case .text(let decoded) = try await TextFileDecoder.decode(data) else { return nil }
        let unit: DiffText.LineBreakUnit = switch decoded.format.encoding {
        case .utf16LittleEndian: .utf16LittleEndian
        case .utf16BigEndian: .utf16BigEndian
        case .utf8, .shiftJIS, .eucJP: .byte
        }
        return try side(text: DiffText(bytes: Array(data), unit: unit), string: decoded.text, lineIndex: decoded.lineIndex, format: decoded.format)
    }

    /// 比べるテキスト `text` と、その復号した文字列 `string`（行頭の表 `lineIndex`）から片側を作る。表示用の行と、
    /// 多数派の改行コードを求める
    /// - Throws: キャンセルされたら `CancellationError`
    static func side(text: DiffText, string: String, lineIndex index: LineIndex, format: TextFormat?) throws -> Side {
        let string = string as NSString
        var statistics = LineEndingStatistics()
        var lines: [String] = []
        lines.reserveCapacity(text.lineCount)
        for line in 0..<text.lineCount {
            if line % 4_096 == 0 { try Task.checkCancellation() }
            guard line < index.lineCount else {
                lines.append("")
                continue
            }
            let range = index.range(ofLine: line)
            lines.append(string.substring(with: NSRange(location: range.lowerBound, length: range.count)))
            switch index.lineEnding(ofLine: line) {
            case .lf: statistics.lf += 1
            case .crlf: statistics.crlf += 1
            case .cr: statistics.cr += 1
            case nil: break
            }
        }
        return Side(text: text, lines: lines, format: format, lineEnding: statistics.dominant)
    }
}
