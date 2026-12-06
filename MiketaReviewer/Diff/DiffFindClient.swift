import AppKit
import DiffCore

/// 差分ビューの検索のクライアント（T45。設計書 8.2 の「移動、選択、コピー、検索」）。
///
/// 表の行の片側ごとの本文を区間としてつないだ文字列（`DiffTextSegments`）を `NSTextFinder` に見せる。区間ごとに検索の境界にするので、
/// 行をまたいで一致しない。一致を選ぶと差分ビューの文字の選択にする。文字列は行が変わるたびに作り直す
@MainActor
final class DiffFindClient: NSObject, NSTextFinderClient {
    private weak var controller: DiffViewController?
    private var cachedSegments: DiffTextSegments?

    init(controller: DiffViewController) {
        self.controller = controller
    }

    /// 行が変わった（展開、レイアウトの切り替え、内容の置き換え）。文字列を作り直す
    func invalidate() {
        cachedSegments = nil
    }

    var segments: DiffTextSegments {
        if let cachedSegments { return cachedSegments }
        let segments = controller.map {
            DiffTextSegments(rows: $0.rows.rows, layout: $0.layout, oldLines: $0.content.oldLines, newLines: $0.content.newLines)
        } ?? DiffTextSegments(rows: [], layout: .sideBySide, oldLines: [], newLines: [])
        cachedSegments = segments
        return segments
    }

    private func text(of segment: DiffTextSegments.Segment) -> String {
        guard let controller else { return "" }
        return DiffRowText.text(of: segment.line, oldLines: controller.content.oldLines, newLines: controller.content.newLines)
    }

    // MARK: - 文字列

    var isSelectable: Bool { true }
    var allowsMultipleSelection: Bool { false }
    var isEditable: Bool { false }

    func string(at characterIndex: Int, effectiveRange outRange: NSRangePointer, endsWithSearchBoundary outFlag: UnsafeMutablePointer<ObjCBool>) -> String {
        outFlag.pointee = true
        guard let segment = segments.segment(containing: characterIndex) else {
            outRange.pointee = NSRange(location: segments.length, length: 0)
            return ""
        }
        outRange.pointee = NSRange(segment.range)
        return text(of: segment)
    }

    func stringLength() -> Int {
        segments.length
    }

    // MARK: - 選択

    var firstSelectedRange: NSRange {
        guard let selection = controller?.textSelection else {
            return NSRange(location: 0, length: 0)
        }
        return NSRange(segments.range(of: selection))
    }

    var selectedRanges: [NSValue] {
        get { [NSValue(range: firstSelectedRange)] }
        set {
            guard let range = newValue.first?.rangeValue, let bounds = Range(range),
                  let selection = segments.selection(for: bounds) else { return }
            controller?.selectText(selection)
        }
    }

    func scrollRangeToVisible(_ range: NSRange) {
        guard let bounds = Range(range), let selection = segments.selection(for: bounds) else { return }
        controller?.scrollTextToVisible(selection)
    }

    // MARK: - 見えている範囲と印

    var visibleCharacterRanges: [NSValue] {
        guard let rows = controller?.visibleRowRange else { return [] }
        let range = segments.range(ofRows: rows)
        return range.isEmpty ? [] : [NSValue(range: NSRange(range))]
    }

    func contentView(at index: Int, effectiveCharacterRange outRange: NSRangePointer) -> NSView {
        guard let controller, let segment = segments.segment(containing: index),
              let cell = controller.lineCell(atRow: segment.row) else {
            outRange.pointee = NSRange(location: index, length: 0)
            return controller?.tableView ?? NSView()
        }
        outRange.pointee = NSRange(segment.range)
        return cell
    }

    func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        guard let controller, let bounds = Range(range), let segment = segments.segment(containing: bounds.lowerBound),
              let cell = controller.lineCell(atRow: segment.row) else { return nil }
        let local = (bounds.lowerBound - segment.range.lowerBound)..<(min(bounds.upperBound, segment.range.upperBound) - segment.range.lowerBound)
        let rects = cell.rects(forCharacters: local, in: segment.column)
        return rects.isEmpty ? nil : rects.map { NSValue(rect: $0) }
    }

    func drawCharacters(in range: NSRange, forContentView view: NSView) {
        guard let cell = view as? DiffLineCellView, let bounds = Range(range),
              let segment = segments.segment(containing: bounds.lowerBound) else { return }
        let local = (bounds.lowerBound - segment.range.lowerBound)..<(min(bounds.upperBound, segment.range.upperBound) - segment.range.lowerBound)
        cell.drawCharacters(local, in: segment.column)
    }
}
