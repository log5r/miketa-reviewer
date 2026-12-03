import Foundation
import Testing
import WorkspaceKit

struct DiskFingerprintTests {
    static let stamp = FileStamp(modificationSeconds: 1_800_000_000, modificationNanoseconds: 123_456_789, size: 3)

    @Test func hashIsSHA256OfContents() {
        // 期待値は `printf abc | shasum -a 256` で求めたもの
        #expect(ContentHash(of: Data("abc".utf8)).description
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func identicalWhenStampAndContentMatch() {
        let recorded = DiskFingerprint(contents: Data("abc".utf8), stamp: Self.stamp)
        let current = DiskFingerprint(contents: Data("abc".utf8), stamp: Self.stamp)
        #expect(recorded.compare(with: current) == .identical)
        #expect(recorded.matches(Self.stamp))
    }

    @Test func metadataOnlyWhenOnlyModificationTimeChanges() {
        // 内容が同じ変更（更新時刻だけが変わる）は外部変更として扱わないための区別
        let recorded = DiskFingerprint(contents: Data("abc".utf8), stamp: Self.stamp)
        var touched = Self.stamp
        touched.modificationNanoseconds += 1
        let current = DiskFingerprint(contents: Data("abc".utf8), stamp: touched)
        #expect(recorded.compare(with: current) == .metadataOnly)
        #expect(!recorded.matches(touched))
    }

    @Test func contentChangedWhenHashDiffers() {
        let recorded = DiskFingerprint(contents: Data("abc".utf8), stamp: Self.stamp)
        // 同じサイズ・同じスタンプでも内容が違えば変更
        #expect(recorded.compare(with: DiskFingerprint(contents: Data("abd".utf8), stamp: Self.stamp)) == .contentChanged)
        var longer = Self.stamp
        longer.size = 4
        #expect(recorded.compare(with: DiskFingerprint(contents: Data("abcd".utf8), stamp: longer)) == .contentChanged)
    }

    @Test func codableRoundTrip() throws {
        let fingerprint = DiskFingerprint(contents: Data("abc".utf8), stamp: Self.stamp)
        let data = try JSONEncoder().encode(fingerprint)
        #expect(try JSONDecoder().decode(DiskFingerprint.self, from: data) == fingerprint)
    }
}
