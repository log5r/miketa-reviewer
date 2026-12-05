import AgentKit
import Foundation
import Testing

struct AgentModelTests {
    // MARK: JSONValue

    @Test func jsonValueRoundTrips() throws {
        let text = #"{"a":[1,2.5,"x",true,null],"b":{"c":"日本語"},"n":-9007199254740993}"#
        let value = try #require(JSONValue(parsing: Data(text.utf8)))
        #expect(value["a"]?[0] == .integer(1))
        #expect(value["a"]?[1] == .number(2.5))
        #expect(value["a"]?[3]?.boolValue == true)
        #expect(value["a"]?[4]?.isNull == true)
        #expect(value["b"]?["c"]?.stringValue == "日本語")
        // Double で表せない整数も失わない
        #expect(value["n"]?.integerValue == -9_007_199_254_740_993)
        #expect(JSONValue(parsing: value.serialized()) == value)
        // キーを並べ替えるので、同じ値から同じバイト列になる
        #expect(String(decoding: JSONValue.object(["b": 1, "a": 2]).serialized(), as: UTF8.self) == #"{"a":2,"b":1}"#)
    }

    @Test func serializedJSONHasNoNewlines() {
        let value: JSONValue = ["text": "line1\nline2\r\n"]
        #expect(!value.serialized().contains(0x0A))
        #expect(JSONValue(parsing: value.serialized()) == value)
    }

    @Test func unreadableJSONIsNil() {
        #expect(JSONValue(parsing: Data("{".utf8)) == nil)
        #expect(JSONValue(parsing: Data()) == nil)
    }

    @Test func messageIDFromJSON() {
        #expect(MessageID(.integer(3)) == .integer(3))
        #expect(MessageID(.number(4)) == .integer(4))
        #expect(MessageID("abc") == .string("abc"))
        #expect(MessageID(.bool(true)) == nil)
        #expect(MessageID(.null) == nil)
    }

    // MARK: 版

    @Test func versionParsingAndComparison() throws {
        let version = try #require(AgentVersion(parsing: "2.1.337 (Claude Code)"))
        #expect(version.components == [2, 1, 337])
        #expect(AgentVersion(parsing: "v0.128.0") == AgentVersion([0, 128, 0]))
        #expect(AgentVersion(parsing: "unknown") == nil)
        #expect(AgentVersion(parsing: "2..1") == nil)
        #expect(AgentVersion([2, 1, 325]) < version)
        #expect(AgentVersion([2, 2]) > version)
        #expect(AgentVersion([2, 1]) == AgentVersion([2, 1, 0]))
        #expect(Set([AgentVersion([2, 1]), AgentVersion([2, 1, 0])]).count == 1)
        #expect(version.description == "2.1.337")
    }

    // MARK: 検出

    @Test func detectionIsUsableOnlyWhenFoundCompatibleAndNotLoggedOut() {
        let executable = URL(filePath: "/usr/local/bin/claude")
        func detection(_ compatibility: AgentDetection.Compatibility, _ login: AgentDetection.LoginState, found: Bool = true) -> AgentDetection {
            AgentDetection(
                provider: .claudeCode,
                executable: found ? executable : nil,
                source: found ? .path : nil,
                version: AgentVersion([2, 1, 337]),
                compatibility: compatibility,
                login: login
            )
        }
        #expect(detection(.verified, .loggedIn).isUsable)
        #expect(detection(.newerThanVerified(verifiedUpTo: AgentVersion([2, 1, 337])), .loggedIn).isUsable)
        // ログインの状態を確かめられなければ使ってみる（CLI がエラーを返す）
        #expect(detection(.verified, .unknown).isUsable)
        #expect(!detection(.verified, .notLoggedIn).isUsable)
        #expect(!detection(.tooOld(minimum: AgentVersion([2, 1, 337])), .loggedIn).isUsable)
        #expect(!detection(.unknown, .loggedIn).isUsable)
        #expect(!detection(.verified, .loggedIn, found: false).isUsable)
    }

    @Test func compatibilityComparesWithTheRange() {
        let minimum = AgentVersion([2, 1, 337])
        let verified = AgentVersion([2, 1, 400])
        func compare(_ version: AgentVersion?) -> AgentDetection.Compatibility {
            AgentDetection.Compatibility(version: version, minimum: minimum, verifiedUpTo: verified)
        }
        #expect(compare(nil) == .unknown)
        #expect(compare(AgentVersion([2, 1, 336])) == .tooOld(minimum: minimum))
        #expect(compare(AgentVersion([2, 1, 337])) == .verified)
        #expect(compare(AgentVersion([2, 1, 400, 0])) == .verified)
        #expect(compare(AgentVersion([2, 1, 401])) == .newerThanVerified(verifiedUpTo: verified))
        #expect(compare(AgentVersion([3])) == .newerThanVerified(verifiedUpTo: verified))
    }

    @Test func problemNamesWhatToFixFirst() {
        let minimum = AgentVersion([2, 1, 337])
        let old = AgentVersion([2, 0])
        func detection(
            found: Bool = true,
            version: AgentVersion? = AgentVersion([2, 1, 337]),
            login: AgentDetection.LoginState = .loggedIn,
            failure: AgentDetection.LocateFailure? = nil
        ) -> AgentDetection {
            AgentDetection(
                provider: .claudeCode,
                executable: found ? URL(filePath: "/usr/local/bin/claude") : nil,
                source: found ? .path : nil,
                version: version,
                compatibility: AgentDetection.Compatibility(version: version, minimum: minimum, verifiedUpTo: minimum),
                login: login,
                locateFailure: failure
            )
        }
        let override = URL(filePath: "/opt/claude")
        #expect(detection(found: false, failure: .overrideNotRunnable(override)).problem
            == .invalidOverride(.overrideNotRunnable(override)))
        #expect(detection(found: false, failure: .failed).problem == .notFound)
        #expect(detection(found: false).problem == .notFound)
        #expect(detection(version: nil, login: .notLoggedIn).problem == .versionUnknown)
        #expect(detection(version: old, login: .notLoggedIn).problem == .tooOld(installed: old, minimum: minimum))
        #expect(detection(login: .notLoggedIn).problem == .notLoggedIn)
        #expect(detection(login: .unknown).problem == nil)
        #expect(detection().problem == nil)
    }

    // MARK: 権限要求、参照

    @Test func permissionRequestExposesTheProposedEdit() {
        let edit = FileEdit.replace(path: "src/a.swift", oldString: "a", newString: "b", replaceAll: true)
        let request = PermissionRequest(
            id: "p1",
            toolCall: ToolCall(id: "t1", name: "Edit", kind: .edit, title: "src/a.swift", content: [.text("x"), .edit(edit)]),
            options: [.allowOnce, .allowAlways, .rejectOnce]
        )
        #expect(request.proposedEdit == edit)
        #expect(request.proposedEdit?.path == "src/a.swift")
        #expect(FileEdit.write(path: "b.txt", content: "").path == "b.txt")
    }

    @Test func folderReferencesHaveNoLineRange() {
        #expect(FileReference(path: "src", lines: 1...3, isDirectory: true).lines == nil)
        #expect(FileReference(path: "src/a.swift", lines: 4...9).lines == 4...9)
    }

    @Test func terminationIsUnexpectedUnlessClosed() {
        #expect(!AgentTermination(reason: .closed).isUnexpected)
        #expect(AgentTermination(reason: .exited(1), diagnostics: "error").isUnexpected)
        #expect(AgentTermination(reason: .signaled(9)).isUnexpected)
    }
}
