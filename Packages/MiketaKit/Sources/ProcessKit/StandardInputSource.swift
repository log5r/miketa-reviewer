import Darwin
import Foundation
import System

/// 子プロセスの標準入力に渡すファイル記述子を作る（設計書 4.1 の「標準入力」）。
///
/// 内容は一時ファイル（作った直後に削除する）に書いて渡す。パイプにすると、子プロセスが読まずに終わったときに
/// アプリ側の書き込みで SIGPIPE が起き、アプリが終了するためである（swift-subprocess は SIGPIPE を抑止しない）。
/// ファイルなら、子プロセスが読まなくても、孫プロセスが標準入力を持ち続けても、書き込みが止まることはない。
enum StandardInputSource {
    /// `contents` を読み出せる記述子を返す。nil なら `/dev/null`。記述子は close-on-exec で開き、
    /// 呼び出し側が閉じる
    static func open(_ contents: Data?) throws(ProcessError) -> FileDescriptor {
        guard let contents else {
            let fd = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw .ioFailed(errno: errno) }
            return FileDescriptor(rawValue: fd)
        }

        let descriptor = try UnlinkedTemporaryFile.open(prefix: "MiketaStandardInput")
        do {
            _ = try descriptor.writeAll(contents)
            _ = try descriptor.seek(offset: 0, from: .start)
        } catch {
            try? descriptor.close()
            throw .ioFailed(errno: (error as? Errno)?.rawValue)
        }
        return descriptor
    }
}
