import Foundation
@testable import GitCLI
import ProcessKit
import Testing

/// git に渡す環境変数と引数（設計書 4.4）
struct GitEnvironmentTests {
    /// 対象を変えうる変数と、保つべき変数を混ぜたシェルの環境
    static let shell = ProcessEnvironment([
        "PATH": "/usr/bin:/bin",
        "HOME": "/Users/someone",
        "SSH_AUTH_SOCK": "/tmp/agent.sock",
        "LANG": "ja_JP.UTF-8",
        "LC_ALL": "ja_JP.UTF-8",
        "GIT_DIR": "/elsewhere/.git",
        "GIT_WORK_TREE": "/elsewhere",
        "GIT_INDEX_FILE": "/elsewhere/index",
        "GIT_OBJECT_DIRECTORY": "/elsewhere/objects",
        "GIT_COMMON_DIR": "/elsewhere/common",
        "GIT_CONFIG": "/elsewhere/config",
        "GIT_CONFIG_COUNT": "1",
        "GIT_CONFIG_KEY_0": "color.ui",
        "GIT_CONFIG_VALUE_0": "always",
        "GIT_CONFIG_PARAMETERS": "'core.pager'='less'",
        "GIT_CONFIG_GLOBAL": "/elsewhere/gitconfig",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_OPTIONAL_LOCKS": "1",
        "GIT_TERMINAL_PROMPT": "1",
        "GIT_EDITOR": "vim",
        "GIT_SSH_COMMAND": "ssh -i key",
    ])

    @Test(arguments: [GitCommand.Access.read, .write])
    func removesVariablesThatChangeTheTarget(access: GitCommand.Access) {
        let environment = GitRepositoryExecutor.makeEnvironment(from: Self.shell, access: access)
        for name in [
            "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_CONFIG",
            "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0", "GIT_CONFIG_PARAMETERS",
            "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM",
        ] {
            #expect(environment[name] == nil, "\(name) should be removed")
        }
    }

    @Test(arguments: [GitCommand.Access.read, .write])
    func fixesLanguageAndPrompts(access: GitCommand.Access) {
        let environment = GitRepositoryExecutor.makeEnvironment(from: Self.shell, access: access)
        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment["LC_ALL"] == "en_US.UTF-8")
        #expect(environment["GIT_TERMINAL_PROMPT"] == "0")
        #expect(environment["GIT_EDITOR"] == "true")
        #expect(environment["GIT_LITERAL_PATHSPECS"] == "1")
    }

    @Test(arguments: [GitCommand.Access.read, .write])
    func keepsTheUserSettings(access: GitCommand.Access) {
        let environment = GitRepositoryExecutor.makeEnvironment(from: Self.shell, access: access)
        #expect(environment["PATH"] == "/usr/bin:/bin")
        #expect(environment["HOME"] == "/Users/someone")
        #expect(environment["SSH_AUTH_SOCK"] == "/tmp/agent.sock")
        #expect(environment["GIT_SSH_COMMAND"] == "ssh -i key")
    }

    @Test func optionalLocksAreTurnedOffOnlyForReads() {
        let read = GitRepositoryExecutor.makeEnvironment(from: Self.shell, access: .read)
        let write = GitRepositoryExecutor.makeEnvironment(from: Self.shell, access: .write)
        #expect(read["GIT_OPTIONAL_LOCKS"] == "0")
        #expect(write["GIT_OPTIONAL_LOCKS"] == nil)
    }

    @Test func overridesAreAddedAfterRemoving() {
        let environment = GitRepositoryExecutor.makeEnvironment(
            from: Self.shell,
            access: .write,
            overrides: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        )
        #expect(environment["GIT_CONFIG_NOSYSTEM"] == "1")
        #expect(environment["GIT_CONFIG_GLOBAL"] == "/dev/null")
        #expect(environment["GIT_CONFIG_COUNT"] == nil)
    }

    @Test func specPutsTheCommonArgumentsFirst() {
        let executor = GitRepositoryExecutor(
            repository: URL(filePath: "/repo", directoryHint: .isDirectory),
            git: URL(filePath: "/usr/local/bin/git"),
            environment: Self.shell
        )
        let spec = executor.makeSpec(for: GitCommand(["status", "-z"], access: .read, standardInput: Data("in".utf8)))
        #expect(spec.executable == URL(filePath: "/usr/local/bin/git"))
        #expect(spec.arguments == ["--no-pager", "-c", "color.ui=false", "status", "-z"])
        #expect(spec.workingDirectory == URL(filePath: "/repo", directoryHint: .isDirectory))
        #expect(spec.standardInput == Data("in".utf8))
        #expect(spec.environment["GIT_OPTIONAL_LOCKS"] == "0")
    }

    /// 1 回の実行に限る環境変数と設定（T36。設計書 4.4）。設定は `GIT_CONFIG_COUNT` で渡し、既にあれば番号を続ける
    @Test func commandEnvironmentAndConfiguration() {
        var command = GitCommand(["write-tree"], access: .write)
        command.environment = ["GIT_INDEX_FILE": "/tmp/index", "GIT_AUTHOR_NAME": "MiketaReviewer"]
        command.configuration = [("core.hooksPath", "/dev/null"), ("core.splitIndex", "false")]
        let overrides = ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "credential.helper", "GIT_CONFIG_VALUE_0": "x"]

        let environment = GitRepositoryExecutor.makeEnvironment(
            from: Self.shell, access: .write, overrides: overrides, command: command
        )

        // 継承した GIT_INDEX_FILE は除かれるが、実行に限るものは付く
        #expect(environment["GIT_INDEX_FILE"] == "/tmp/index")
        #expect(environment["GIT_AUTHOR_NAME"] == "MiketaReviewer")
        #expect(environment["GIT_CONFIG_COUNT"] == "3")
        #expect(environment["GIT_CONFIG_KEY_0"] == "credential.helper")
        #expect(environment["GIT_CONFIG_KEY_1"] == "core.hooksPath")
        #expect(environment["GIT_CONFIG_VALUE_1"] == "/dev/null")
        #expect(environment["GIT_CONFIG_KEY_2"] == "core.splitIndex")
        #expect(environment["GIT_CONFIG_VALUE_2"] == "false")

        // 設定がなければ GIT_CONFIG_COUNT を足さない
        let plain = GitRepositoryExecutor.makeEnvironment(from: Self.shell, access: .write, command: GitCommand(["status"], access: .write))
        #expect(plain["GIT_CONFIG_COUNT"] == nil)
    }
}
