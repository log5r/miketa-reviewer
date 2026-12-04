import AppKit
import DiffCore

/// スクローラの横の変更の位置の帯（T45。設計書 8.2 の「移動、選択、コピー、検索」。仕様 DF-06）。
///
/// 変更ごとに、表の行の位置の割合で印を描く。重ね表示のスクローラはふだん隠れているので、スクローラの溝には描かず、
/// 表のスクロールビューの右に常に出す帯にする。クリックすると、その位置を差分ビューに知らせる
final class DiffChangeOverviewView: NSView {
    static let width: CGFloat = 6

    /// 1 つの印
    struct Mark: Equatable {
        enum Kind: Equatable {
            case added
            case removed
            case modified
        }

        /// 表全体の高さに対する位置（0〜1）
        var range: ClosedRange<Double>
        var kind: Kind
    }

    var marks: [Mark] = [] {
        didSet {
            guard marks != oldValue else { return }
            needsDisplay = true
        }
    }

    /// 帯をクリックした。引数は表全体の高さに対する位置（0〜1）
    var clickHandler: ((Double) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width, height: NSView.noIntrinsicMetric)
    }

    /// 変更の行の範囲と変更の種類から印を作る
    static func marks(changeRows: [Range<Int>], changes: [LineChange], rowCount: Int) -> [Mark] {
        guard rowCount > 0 else { return [] }
        return zip(changeRows, changes).map { rows, change in
            let kind: Mark.Kind = change.old.isEmpty ? .added : change.new.isEmpty ? .removed : .modified
            let lower = Double(rows.lowerBound) / Double(rowCount)
            let upper = Double(rows.upperBound) / Double(rowCount)
            return Mark(range: lower...max(upper, lower), kind: kind)
        }
    }

    static func color(for kind: Mark.Kind) -> NSColor {
        switch kind {
        case .added: .systemGreen
        case .removed: .systemRed
        case .modified: .systemBlue
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.minX, y: bounds.minY, width: 1, height: bounds.height).fill()
        let height = bounds.height
        for mark in marks {
            let minY = (mark.range.lowerBound * height).rounded(.down)
            let maxY = max((mark.range.upperBound * height).rounded(.up), minY + 2)
            Self.color(for: mark.kind).setFill()
            NSRect(x: bounds.minX + 1, y: minY, width: bounds.width - 1, height: maxY - minY).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard bounds.height > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        clickHandler?(min(max(Double(point.y / bounds.height), 0), 1))
    }
}
