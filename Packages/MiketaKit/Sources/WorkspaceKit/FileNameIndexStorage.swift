import Foundation

/// ファイル名の索引の中身の写し（設計 2.5）。値型で、検索はこれをメインアクターの外へ渡して行う。
///
/// メモリを抑えるため、ディレクトリとファイルを分けて持つ。ディレクトリは相対パスと、その NFC の UTF-16 を 1 つずつ持ち、
/// ファイルは属するディレクトリの番号と、名前の NFC の UTF-16 だけを持つ（保存された名前が NFC と違うときだけ、その形も持つ）。
/// パスの文字列はファイルごとには持たない。削除した位置は空き（nil）にして使い回す。
public struct FileNameIndexSnapshot: Sendable {
    struct Directory: Sendable {
        /// ルートからの相対パス（一覧が返した形のまま）
        let path: WorkspacePath
        /// `path` の文字列を NFC にした UTF-16。ルートでは空
        let units: [UInt16]
    }

    struct File: Sendable {
        /// 属するディレクトリ（`directories` の位置）
        let directory: Int32
        /// 名前を NFC にした UTF-16
        let units: [UInt16]
        /// 保存された名前の形が NFC と違うとき（NFD など）だけ、その形。開くときのパスに使う（設計 3.5）
        let storedName: String?

        var name: String {
            storedName ?? String(decoding: units, as: UTF16.self)
        }
    }

    var directories: [Directory?] = []
    var files: [File?] = []
    /// 索引にあるファイルの数
    public internal(set) var fileCount = 0

    public init() {}

    /// ファイルの相対パス（保存された名前の形）
    func path(of file: File) -> WorkspacePath {
        directories[Int(file.directory)]!.path.appending(file.name)
    }

    /// 索引にあるすべてのファイルの相対パス（順序は決めない。テスト用）
    public var allPaths: Set<WorkspacePath> {
        Set(files.compactMap { $0.map(path(of:)) })
    }
}

/// 一覧から作った、索引に入れる項目（メインアクターの外で作る）
struct PreparedIndexBatch: Sendable {
    struct Directory: Sendable {
        let path: WorkspacePath
        let units: [UInt16]
    }

    struct File: Sendable {
        let directory: WorkspacePath
        let name: String
        let units: [UInt16]
        let storesName: Bool
    }

    var directories: [Directory] = []
    var files: [File] = []

    var isEmpty: Bool { directories.isEmpty && files.isEmpty }

    /// 一覧の項目から、索引の対象（`scope`）のファイルと、中に入るディレクトリを取り出し、NFC の UTF-16 を作る。
    /// ファイルの親のディレクトリも入れる（索引にまだなければ足すため）
    static func make(from entries: [FileEntry], scope: FileIndexScope) throws -> PreparedIndexBatch {
        var batch = PreparedIndexBatch()
        var seenDirectories: Set<WorkspacePath> = []
        func addDirectory(_ path: WorkspacePath) {
            guard seenDirectories.insert(path).inserted else { return }
            batch.directories.append(Directory(path: path, units: FuzzyText.nfcUnits(path.description)))
        }
        for (offset, entry) in entries.enumerated() {
            if offset % 256 == 0 { try Task.checkCancellation() }
            if entry.kind == .directory {
                if scope.descendsInto(directoryNamed: entry.name) {
                    addDirectory(entry.path)
                }
                continue
            }
            guard scope.includesKind(entry.kind), let parent = entry.path.parent else { continue }
            addDirectory(parent)
            let name = entry.name
            let units = FuzzyText.nfcUnits(name)
            let storesName = !name.utf16.elementsEqual(units)
            batch.files.append(File(directory: parent, name: name, units: units, storesName: storesName))
        }
        return batch
    }

    /// ファイルの相対パス（git の一覧。T41）から作る。種類は確かめない。ファイルの親のディレクトリも入れる
    static func make(files paths: [WorkspacePath]) throws -> PreparedIndexBatch {
        var batch = PreparedIndexBatch()
        var seenDirectories: Set<WorkspacePath> = []
        for (offset, path) in paths.enumerated() {
            if offset % 256 == 0 { try Task.checkCancellation() }
            guard let parent = path.parent else { continue }
            if seenDirectories.insert(parent).inserted {
                batch.directories.append(Directory(path: parent, units: FuzzyText.nfcUnits(parent.description)))
            }
            let name = path.name
            let units = FuzzyText.nfcUnits(name)
            let storesName = !name.utf16.elementsEqual(units)
            batch.files.append(File(directory: parent, name: name, units: units, storesName: storesName))
        }
        return batch
    }
}

/// 索引の表（設計 2.5）。値型なので、git の一覧からはメインアクターの外で作って渡す（T41）。写し（`snapshot`）と、更新に使う引き当て（パスから位置）を持つ。メインアクターの索引が 1 つ持つ
struct FileNameIndexTable: Sendable {
    private struct FileKey: Hashable {
        let directory: Int32
        /// 名前の NFC の UTF-16。NFC と NFD の同じ名前は同じキーになる。ファイルの記録と同じ配列を共有し、名前を二重に持たない
        let name: [UInt16]
    }

    private(set) var snapshot = FileNameIndexSnapshot()
    private var directorySlots: [WorkspacePath: Int32] = [:]
    private var fileSlots: [FileKey: Int32] = [:]
    private var freeDirectorySlots: [Int32] = []
    private var freeFileSlots: [Int32] = []

    var fileCount: Int { snapshot.fileCount }

    /// `path` がディレクトリとして索引にあるか
    func containsDirectory(_ path: WorkspacePath) -> Bool {
        directorySlots[path] != nil
    }

    /// 項目を入れる。同じディレクトリの同じ名前のファイルは置き換える
    mutating func insert(_ batch: PreparedIndexBatch) {
        for directory in batch.directories where directorySlots[directory.path] == nil {
            addDirectory(directory.path, units: directory.units)
        }
        for file in batch.files {
            let directory = directorySlots[file.directory]
                ?? addDirectory(file.directory, units: FuzzyText.nfcUnits(file.directory.description))
            let record = FileNameIndexSnapshot.File(
                directory: directory, units: file.units, storedName: file.storesName ? file.name : nil
            )
            let key = FileKey(directory: directory, name: file.units)
            if let slot = fileSlots[key] {
                snapshot.files[Int(slot)] = record
                continue
            }
            let slot: Int32
            if let free = freeFileSlots.popLast() {
                slot = free
                snapshot.files[Int(slot)] = record
            } else {
                slot = Int32(snapshot.files.count)
                snapshot.files.append(record)
            }
            fileSlots[key] = slot
            snapshot.fileCount += 1
        }
    }

    /// `path` のファイルと、`path` がディレクトリならその配下をすべて除く
    mutating func remove(_ path: WorkspacePath) {
        if let parent = path.parent, let directory = directorySlots[parent],
           let slot = fileSlots.removeValue(forKey: FileKey(directory: directory, name: FuzzyText.nfcUnits(path.name))) {
            removeFile(at: slot)
        }
        guard directorySlots[path] != nil else { return }
        var removed: Set<Int32> = []
        for (directoryPath, slot) in directorySlots where directoryPath.isSelfOrDescendant(of: path) {
            removed.insert(slot)
        }
        for slot in snapshot.files.indices {
            guard let file = snapshot.files[slot], removed.contains(file.directory) else { continue }
            fileSlots[FileKey(directory: file.directory, name: file.units)] = nil
            removeFile(at: Int32(slot))
        }
        for slot in removed {
            if let directory = snapshot.directories[Int(slot)] {
                directorySlots[directory.path] = nil
            }
            snapshot.directories[Int(slot)] = nil
            freeDirectorySlots.append(slot)
        }
    }

    @discardableResult
    private mutating func addDirectory(_ path: WorkspacePath, units: [UInt16]) -> Int32 {
        let record = FileNameIndexSnapshot.Directory(path: path, units: units)
        let slot: Int32
        if let free = freeDirectorySlots.popLast() {
            slot = free
            snapshot.directories[Int(slot)] = record
        } else {
            slot = Int32(snapshot.directories.count)
            snapshot.directories.append(record)
        }
        directorySlots[path] = slot
        return slot
    }

    private mutating func removeFile(at slot: Int32) {
        guard snapshot.files[Int(slot)] != nil else { return }
        snapshot.files[Int(slot)] = nil
        freeFileSlots.append(slot)
        snapshot.fileCount -= 1
    }
}
