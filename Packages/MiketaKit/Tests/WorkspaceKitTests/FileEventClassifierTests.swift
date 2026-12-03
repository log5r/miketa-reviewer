import Testing
import WorkspaceKit

struct FileEventClassifierTests {
    private func event(_ string: String, _ scope: ChangeScope = .item) -> FileSystemEvent {
        FileSystemEvent(path: WorkspacePath(string)!, scope: scope)
    }

    @Test(arguments: ["a.txt", "src/main.swift", ".gitignore", ".github/workflows/ci.yml", "dir/.git-keep", ".DS_Store"])
    func routesWorkTreeEvents(_ path: String) {
        let route = FileEventClassifier.route(event(path))
        #expect(route.workTree == event(path))
        #expect(!route.repository)
    }

    @Test(arguments: [".git", ".git/HEAD", ".git/index", ".git/refs/heads/main", ".git/config", ".git/logs/HEAD"])
    func routesGitDirectoryEventsToRepository(_ path: String) {
        let route = FileEventClassifier.route(event(path))
        #expect(route.workTree == nil)
        #expect(route.repository)
    }

    @Test(arguments: [
        ".git/objects", ".git/objects/ab/cdef", ".git/index.lock", ".git/refs/heads/main.lock", ".git/HEAD.lock",
        ".git/FETCH_HEAD", ".git/COMMIT_EDITMSG", ".git/miketa", ".git/miketa/index-123",
    ])
    func ignoresNoisyGitNames(_ path: String) {
        #expect(FileEventClassifier.route(event(path)) == .ignored)
        #expect(FileEventClassifier.route(event(path, .subtree)) == .ignored)
    }

    @Test func doesNotIgnoreSimilarNamesDeeperInGitDirectory() {
        // FETCH_HEAD と COMMIT_EDITMSG を無視するのは .git の直下だけ
        #expect(FileEventClassifier.route(event(".git/refs/remotes/FETCH_HEAD")).repository)
    }

    @Test(arguments: ["vendor/lib/.git", "vendor/lib/.git/index", "a/b/.git/objects/x"])
    func dropsNestedRepositoryEvents(_ path: String) {
        #expect(FileEventClassifier.route(event(path)) == .ignored)
    }

    @Test func routesRootSubtreeToBothChannels() {
        let route = FileEventClassifier.route(event("", .subtree))
        #expect(route.workTree == event("", .subtree))
        #expect(route.repository)
        // ルート自身の属性の変化は作業ツリーだけ
        #expect(!FileEventClassifier.route(event("", .item)).repository)
    }

    @Test func hostExclusionsAreIgnoredDirectories() {
        #expect(FileEventClassifier.hostExclusions.map(\.description) == [".git/objects", ".git/miketa"])
        for path in FileEventClassifier.hostExclusions {
            #expect(FileEventClassifier.route(FileSystemEvent(path: path.appending("x"), scope: .item)) == .ignored)
        }
    }
}
