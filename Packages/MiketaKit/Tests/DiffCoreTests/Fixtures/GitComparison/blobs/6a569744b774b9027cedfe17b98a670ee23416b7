import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// プロジェクトの骨組みの配線を確かめるテスト。アプリをホストにして、アプリのモジュールと、
/// アプリにリンクしたパッケージのモジュールの両方を読み込めることを確かめる。
@MainActor
struct MiketaReviewerTests {
    @Test func appModuleAndPackageAreLinked() throws {
        _ = ContentView()

        let id = try WorkspaceID(folder: URL(filePath: "/tmp"))
        #expect(id == WorkspaceID(normalizedPath: "/private/tmp"))
    }
}
