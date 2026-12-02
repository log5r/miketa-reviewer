import Darwin
import Foundation
import System

/// 名前を消した一時ファイル。子プロセスとのやり取り（標準入力の内容、シェル環境の結果）に使う。
///
/// 作った直後に名前を消すので、内容は記述子からだけ読み書きでき、記述子を閉じれば消える。
/// mkostemp は 0600 で作り、記述子は close-on-exec で開く。
enum UnlinkedTemporaryFile {
    /// 読み書きできる記述子を返す。呼び出し側が閉じる
    static func open(prefix: String) throws(ProcessError) -> FileDescriptor {
        var template = Array(
            URL(filePath: NSTemporaryDirectory()).appending(path: "\(prefix).XXXXXX")
                .path(percentEncoded: false).utf8CString
        )
        let fd = template.withUnsafeMutableBufferPointer { mkostemp($0.baseAddress!, O_CLOEXEC) }
        guard fd >= 0 else { throw .ioFailed(errno: errno) }
        // 名前を先に消す。内容は記述子からだけ読める
        let unlinkResult = template.withUnsafeBufferPointer { unlink($0.baseAddress!) }
        guard unlinkResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw .ioFailed(errno: code)
        }
        return FileDescriptor(rawValue: fd)
    }

    /// 先頭から終わりまで読む。`limit` バイトを超える内容があれば nil を返す
    static func readAll(_ descriptor: FileDescriptor, limit: Int) throws(ProcessError) -> [UInt8]? {
        do {
            _ = try descriptor.seek(offset: 0, from: .start)
            var bytes: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = try chunk.withUnsafeMutableBytes { try descriptor.read(into: $0) }
                if count == 0 {
                    return bytes
                }
                guard bytes.count + count <= limit else {
                    return nil
                }
                bytes.append(contentsOf: chunk.prefix(count))
            }
        } catch {
            throw .ioFailed(errno: (error as? Errno)?.rawValue)
        }
    }
}
