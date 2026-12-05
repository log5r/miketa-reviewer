import AgentKit
import Foundation
import ProcessKit

/// 長命な実行（`LongRunningProcess`）を行単位の送受信として包む（設計書 6.3、6.7）。
/// 受け取る行は標準出力の行で、送る行には改行を足して標準入力に書く
public struct ProcessLineTransport: LineTransport {
    public let process: any LongRunningProcess

    public init(process: any LongRunningProcess) {
        self.process = process
    }

    public var incomingLines: AsyncThrowingStream<Data, any Error> {
        process.stdoutLines
    }

    public func send(line: Data) async throws {
        var data = line
        data.append(0x0A)
        try await process.write(data)
    }

    public func close() async {
        await process.closeStandardInput()
    }
}
