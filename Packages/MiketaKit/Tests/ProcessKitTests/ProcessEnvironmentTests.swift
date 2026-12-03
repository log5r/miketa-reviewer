import Foundation
@testable import ProcessKit
import Testing

struct ProcessEnvironmentTests {
    @Test func setsAndRemovesValues() {
        var environment = ProcessEnvironment(["PATH": "/usr/bin", "LANG": "ja_JP.UTF-8"])
        environment["LANG"] = "en_US.UTF-8"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["PATH"] = nil
        #expect(environment.variables == ["LANG": "en_US.UTF-8", "GIT_TERMINAL_PROMPT": "0"])
        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment["PATH"] == nil)
    }

    @Test func removesValuesByName() {
        // 設計書 4.4 の「継承した GIT_DIR … GIT_CONFIG_* を除く」
        var environment = ProcessEnvironment([
            "GIT_DIR": "/elsewhere/.git",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_PARAMETERS": "'core.pager'='less'",
            "GIT_AUTHOR_NAME": "Someone",
            "HOME": "/Users/someone",
        ])
        let inherited: Set = ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR"]
        environment.removeValues { inherited.contains($0) || $0.hasPrefix("GIT_CONFIG_") }
        #expect(environment.variables == ["GIT_AUTHOR_NAME": "Someone", "HOME": "/Users/someone"])
    }

    @Test func doesNotDescribeValues() {
        let environment = ProcessEnvironment(["API_TOKEN": "secret-value-123"])
        for text in [
            environment.description,
            environment.debugDescription,
            String(describing: environment),
            String(reflecting: environment),
            "\(environment)",
            { var output = ""; dump(environment, to: &output); return output }(),
        ] {
            #expect(!text.contains("secret-value-123"))
            #expect(!text.contains("API_TOKEN"))
        }
        // CommandSpec を丸ごと出しても値は出ない
        let spec = CommandSpec(
            executable: URL(filePath: "/usr/bin/true"),
            environment: environment,
            workingDirectory: URL(filePath: "/")
        )
        #expect(!String(describing: spec).contains("secret-value-123"))
    }
}

struct TailBufferTests {
    private func append(_ text: String, to buffer: inout TailBuffer) {
        Array(text.utf8).withUnsafeBytes { buffer.append($0) }
    }

    @Test func keepsEverythingWithinLimit() {
        var buffer = TailBuffer(limit: 10)
        append("12345", to: &buffer)
        append("67890", to: &buffer)
        buffer.finish()
        #expect(buffer.bytes == Array("1234567890".utf8))
        #expect(!buffer.isTruncated)
    }

    @Test func keepsOnlyTheTailOverLimit() {
        var buffer = TailBuffer(limit: 4)
        var expected = ""
        for index in 0..<100_000 {
            let chunk = "\(index),"
            expected += chunk
            append(chunk, to: &buffer)
        }
        buffer.finish()
        #expect(buffer.bytes == Array(expected.utf8.suffix(4)))
        #expect(buffer.isTruncated)
    }

    @Test func zeroLimitKeepsNothing() {
        var buffer = TailBuffer(limit: 0)
        append("abc", to: &buffer)
        buffer.finish()
        #expect(buffer.bytes.isEmpty)
        #expect(buffer.isTruncated)
    }
}
