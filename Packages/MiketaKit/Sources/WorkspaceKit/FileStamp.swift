/// ディスク上の指紋（設計 8.1）のうち、内容を読まずに得られる部分（設計 3.5）。
public struct FileStamp: Sendable, Hashable, Codable {
    /// 更新時刻のうち、エポックからの秒
    public var modificationSeconds: Int64
    /// 更新時刻のうち、秒未満のナノ秒
    public var modificationNanoseconds: Int32
    /// サイズ（バイト）
    public var size: Int64

    public init(modificationSeconds: Int64, modificationNanoseconds: Int32, size: Int64) {
        self.modificationSeconds = modificationSeconds
        self.modificationNanoseconds = modificationNanoseconds
        self.size = size
    }
}
