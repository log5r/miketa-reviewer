import GitCLI
import Testing

/// git の版の読み取りと比較（設計書 4.4 の版の検査）
struct GitVersionTests {
    @Test(arguments: [
        ("git version 2.54.0 (Apple Git-157)", GitVersion(major: 2, minor: 54, patch: 0)),
        ("git version 2.45.2.windows.1", GitVersion(major: 2, minor: 45, patch: 2)),
        ("git version 2.31.0.rc1", GitVersion(major: 2, minor: 31, patch: 0)),
        ("git version 2.39.3", GitVersion(major: 2, minor: 39, patch: 3)),
        ("git version 2.40", GitVersion(major: 2, minor: 40, patch: 0)),
        ("git version 2.42.0-rc1", GitVersion(major: 2, minor: 42, patch: 0)),
    ])
    func readsTheVersionLine(line: String, expected: GitVersion) {
        #expect(GitVersion(versionLine: line) == expected)
    }

    @Test(arguments: ["", "git version", "git version x.y", "git version 2", "hub version 2.14.2", "Git Version 2.31.0"])
    func unreadableLinesAreNil(line: String) {
        #expect(GitVersion(versionLine: line) == nil)
    }

    @Test func comparesComponentsInOrder() {
        #expect(GitVersion(major: 2, minor: 37, patch: 9) < .minimum)
        #expect(GitVersion(major: 2, minor: 31) < .minimum)
        #expect(GitVersion(major: 2, minor: 38) == .minimum)
        #expect(GitVersion(major: 2, minor: 38, patch: 1) > .minimum)
        #expect(GitVersion(major: 3, minor: 0) > GitVersion(major: 2, minor: 99, patch: 99))
        #expect(GitVersion(major: 2, minor: 9) < GitVersion(major: 2, minor: 10))
        #expect(GitVersion.minimum.description == "2.38.0")
    }
}
