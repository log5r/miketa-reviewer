import CryptoKit
import Foundation

/// ディスク上のファイルの指紋（設計書 3.4、8.1）。ホストが返す `FileStamp`（更新時刻とサイズ）と、
/// 文書のモデルが読んだ・書いたバイト列から計算する内容のハッシュからなる。
///
/// 開いたときと、自分が書き込んだ直後に記録し、監視から届いた変化をこれと照合して、
/// 自分の保存を外部変更と誤認しないようにする。照合はまずスタンプを比べ（`matches(_:)`）、
/// 違うときだけ内容を読んでハッシュを比べる（`compare(with:)`）。
public struct DiskFingerprint: Sendable, Hashable, Codable {
    /// 更新時刻とサイズ
    public var stamp: FileStamp
    /// 内容の SHA-256
    public var contentHash: ContentHash

    public init(stamp: FileStamp, contentHash: ContentHash) {
        self.stamp = stamp
        self.contentHash = contentHash
    }

    /// 読んだ（書いた）内容と、そのときにホストが返したスタンプから作る
    public init(contents: Data, stamp: FileStamp) {
        self.init(stamp: stamp, contentHash: ContentHash(of: contents))
    }

    /// 別の指紋と比べる。内容のハッシュが違えば `.contentChanged`、
    /// 内容が同じでスタンプ（更新時刻かサイズ）だけが違えば `.metadataOnly`、すべて同じなら `.identical`。
    public func compare(with other: DiskFingerprint) -> FingerprintComparison {
        guard contentHash == other.contentHash else { return .contentChanged }
        return stamp == other.stamp ? .identical : .metadataOnly
    }

    /// スタンプが記録と同じか。内容を読まずに「変わっていない」とみなすための速い照合に使う
    public func matches(_ stamp: FileStamp) -> Bool {
        self.stamp == stamp
    }
}

/// 指紋の比較の結果。
public enum FingerprintComparison: Sendable, Hashable {
    /// スタンプと内容のハッシュがすべて同じ
    case identical
    /// 内容は同じで、スタンプだけが違う（更新時刻だけが変わった場合など）
    case metadataOnly
    /// 内容が違う
    case contentChanged
}

/// 内容の SHA-256（32 バイト）。
public struct ContentHash: Sendable, Hashable, Codable, CustomStringConvertible {
    public let bytes: Data

    /// 内容のハッシュを求める（SHA-256。数 MB で数ミリ秒）
    public init(of contents: Data) {
        bytes = Data(SHA256.hash(data: contents))
    }

    /// 16 進の小文字
    public var description: String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
