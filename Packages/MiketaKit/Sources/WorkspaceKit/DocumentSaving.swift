import Foundation

/// 1 つの文書の保存の結果（設計 2.5。仕様 ED-01、ED-05、NFR-05）。
///
/// `.saved` 以外では書いておらず、文書は未保存のまま残る。
public enum DocumentSaveResult: Sendable, Equatable {
    /// 書いた。未保存の変更がなかったとき（書かなかった）もこれ
    case saved
    /// 表せない文字の確認で「キャンセル」が選ばれたか、保存を待つ間にタブが閉じられた
    case cancelled
    /// 確かめない扱い（`.doNotSave`）で表せない文字があったか、UTF-8 でも表せない文字があった
    case unrepresentableCharacters
    /// ディスクの内容が、最後に読んだ・書いたときから変わっていた。上書きしなかった
    case conflict
    /// ファイルがなかった（移動、名前の変更、削除）。作り直さなかった
    case missing
    /// 書けなかった（権限、容量不足、読み取り専用、そのほか）
    case failed(WorkspaceError)
}

/// 文書ごとの保存の結果（`OpenDocuments.saveAll`）
@MainActor
public struct DocumentSaveOutcome {
    public let document: OpenDocument
    public let result: DocumentSaveResult
}

/// 元のエンコーディングで表せない文字があったときの扱い（仕様 ED-05、計画 8 章 B7）。
@MainActor
public enum UnrepresentableCharacterHandling {
    /// 確かめずに書かない（`.unrepresentableCharacters` を返す）。自動保存とエージェント送信前の保存で使う
    case doNotSave
    /// 確かめる。true が返れば UTF-8（BOM なし）で保存し、以後その文書は UTF-8 になる。false ならキャンセル
    case ask(@MainActor (UnrepresentableCharacters) async -> Bool)
}

/// 元のエンコーディングで表せない文字（確認に渡す）
@MainActor
public struct UnrepresentableCharacters {
    /// 保存しようとした文書
    public let document: OpenDocument
    /// 元のエンコーディング
    public let encoding: TextEncoding
    /// 表せない文字の範囲（UTF-16、文書全体。隣り合うものはまとめてある）
    public let ranges: [Range<Int>]
}

// MARK: - 保存（設計 2.5、8.1）

extension OpenDocuments {
    /// 未保存の変更がある文書（タブの並び順）
    public var documentsWithUnsavedChanges: [OpenDocument] {
        documents.filter(\.hasUnsavedChanges)
    }

    /// 文書を保存する。未保存の変更がなければ書かずに `.saved` を返す。
    ///
    /// - ディスクが最後に読んだ・書いたときから変わっていたら上書きせず `.conflict`、ファイルがなければ作らずに `.missing`
    /// - 元のエンコーディングで表せない文字があれば、`unrepresentableCharacters` に従う（選ばれるまで書かない）
    /// - 同じ文書の保存は同時に 1 つだけで、前の保存（確認の待ちを含む）が終わってから、そのときの内容で写しを取る
    /// - 呼び出し元の Task がキャンセルされても、始めた保存は止めない
    public func save(
        _ document: OpenDocument,
        unrepresentableCharacters handling: UnrepresentableCharacterHandling
    ) async -> DocumentSaveResult {
        let key = ObjectIdentifier(document)
        let previous = saveTasks[key]
        let task = Task { [weak self] () -> DocumentSaveResult in
            _ = await previous?.value
            guard let self else { return .cancelled }
            return await self.performSave(document, handling: handling)
        }
        saveTasks[key] = task
        document.isSaving = true
        let result = await task.value
        // 後に続く保存がなければ、列を空にする
        if saveTasks[key] == task {
            saveTasks[key] = nil
            document.isSaving = false
        }
        return result
    }

    /// 未保存の変更がある文書を、タブの並び順に 1 つずつ保存する（確認を重ねない）。失敗しても残りを続ける
    public func saveAll(unrepresentableCharacters handling: UnrepresentableCharacterHandling) async -> [DocumentSaveOutcome] {
        var outcomes: [DocumentSaveOutcome] = []
        for document in documentsWithUnsavedChanges {
            outcomes.append(DocumentSaveOutcome(document: document, result: await save(document, unrepresentableCharacters: handling)))
        }
        return outcomes
    }

    /// 文書の保存（待っているものを含む）がすべて終わるまで待つ
    public func waitForPendingSaves(of document: OpenDocument) async {
        let key = ObjectIdentifier(document)
        while let task = saveTasks[key] {
            _ = await task.value
            // 列を空にするのは save の呼び出し元が再開してから。同じ Task が残っていても、もう終わっている
            if saveTasks[key] == task { return }
        }
    }

    /// すべての文書（閉じた文書を含む）の保存（待っているものを含む）が終わるまで待つ
    public func waitForPendingSaves() async {
        var finished: [ObjectIdentifier: Task<DocumentSaveResult, Never>] = [:]
        while let (key, task) = saveTasks.first(where: { finished[$0.key] != $0.value }) {
            _ = await task.value
            finished[key] = task
        }
    }

    // MARK: - 本体

    private func performSave(_ document: OpenDocument, handling: UnrepresentableCharacterHandling) async -> DocumentSaveResult {
        guard !document.isClosed else { return .cancelled }
        guard let text = document.textDocument, text.hasUnsavedChanges else { return .saved }
        while true {
            let snapshot = text.makeSaveSnapshot()
            let encoded: TextEncodingResult
            do {
                encoded = try await snapshot.encode()
            } catch {
                // 投げるのはキャンセルだけ（この Task はキャンセルしないので、通常は起きない）
                text.saveDidFail(snapshot)
                return .cancelled
            }
            switch encoded {
            case .unrepresentable(let ranges):
                text.saveDidFail(snapshot)
                guard text.format != .utf8, case .ask(let ask) = handling else {
                    return .unrepresentableCharacters
                }
                let characters = UnrepresentableCharacters(document: document, encoding: text.format.encoding, ranges: ranges)
                guard await ask(characters) else { return .cancelled }
                // 尋ねている間にタブが閉じられたか、中身が変わっていたら書かない
                guard !document.isClosed, document.textDocument === text else { return .cancelled }
                text.changeFormat(to: .utf8)
                // 写しを取り直して、UTF-8 で書く
                continue
            case .encoded(let data):
                return await write(data, snapshot: snapshot, of: text, to: document)
            }
        }
    }

    private func write(
        _ data: Data,
        snapshot: TextSaveSnapshot,
        of text: TextDocument,
        to document: OpenDocument
    ) async -> DocumentSaveResult {
        // ディスクが最後に読んだ・書いたときから変わっていたら上書きしない（ホストが置き換えの直前にも確かめる）
        let precondition = WritePrecondition.unchanged(text.diskFingerprint.stamp)
        let path = document.path
        do {
            let stamp = try await content.writeFile(data, to: path, precondition: precondition)
            text.saveDidSucceed(snapshot, writtenContents: data, stamp: stamp)
            return .saved
        } catch {
            text.saveDidFail(snapshot)
            let result: DocumentSaveResult = switch error {
            case WorkspaceError.modifiedOnDisk: .conflict
            case WorkspaceError.itemNotFound: .missing
            case let error as WorkspaceError: .failed(error)
            case is CancellationError: .cancelled
            default: .failed(.fileSystemFailed(path, errno: EIO))
            }
            Self.logger.error("Could not save a document: \(String(describing: result), privacy: .private)")
            return result
        }
    }
}
