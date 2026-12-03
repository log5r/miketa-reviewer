import XCTest

/// 要素を識別子だけで探す。
///
/// `matching(identifier:)` と添字（`buttons["…"]`）は、識別子のほかにラベルや値、題にも当たる。ファイルツリーの行の
/// 識別子は相対パスなので、名前の文字が同じ別の行（「a.txt」と、値が「Lib/a.txt」の行など）にも当たりうる。
/// 識別子で探すところは、ここの補助で識別子だけと比べる
extension XCUIElementQuery {
    /// 識別子が `identifier` と等しい要素
    func matching(exactIdentifier identifier: String) -> XCUIElementQuery {
        matching(NSPredicate(format: "identifier == %@", identifier))
    }

    /// 識別子が `identifier` と等しい最初の要素
    func element(identifiedBy identifier: String) -> XCUIElement {
        matching(exactIdentifier: identifier).firstMatch
    }
}

extension XCUIElement {
    /// 子孫のうち、識別子が `identifier` と等しい最初の要素（種類は問わない）
    func descendant(identifiedBy identifier: String) -> XCUIElement {
        descendants(matching: .any).element(identifiedBy: identifier)
    }
}
