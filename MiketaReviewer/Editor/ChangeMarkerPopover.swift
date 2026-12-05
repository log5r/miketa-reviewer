import AppKit
import DiffCore
import SyntaxKit
import WorkspaceKit

/// ガターの変更マーカーのポップオーバーの中身（T50。仕様 ED-07）。
///
/// その変更だけの差分（差分ビューの部品をインラインで。前後 3 行の文脈）と、「元に戻す」のボタンを出す。
/// 行番号はファイル全体のもの（旧側が HEAD、新側がエディタ）
final class ChangeMarkerPopoverController: NSViewController {
    static let accessibilityIdentifierValue = "change-marker-popover"
    static let revertButtonIdentifier = "change-marker-revert"

    /// ポップオーバーの幅と、差分の部分の高さの上限
    static let width: CGFloat = 560
    static let maximumDiffHeight: CGFloat = 320

    let marker: ChangeMarker
    let diffViewController: DiffViewController
    let revertButton: NSButton
    private let onRevert: @MainActor (ChangeMarker) -> Void

    /// - Parameters:
    ///   - canRevert: 「元に戻す」を押せるか（印が今の本文と合っていて、編集できる）
    init(
        comparison: ChangeMarkerComparison,
        marker: ChangeMarker,
        title: String,
        style: EditorTextStyle,
        language: LanguageID?,
        canRevert: Bool,
        onRevert: @escaping @MainActor (ChangeMarker) -> Void
    ) {
        self.marker = marker
        self.onRevert = onRevert
        let diff = comparison.fileDiff
        let content = DiffViewContent(
            title: title,
            diff: diff,
            oldLines: DiffViewContent.displayLines(of: diff.old),
            newLines: DiffViewContent.displayLines(of: diff.new)
        )
        diffViewController = DiffViewController(
            content: content, layout: .inline, context: 3, focusedChange: marker.change, style: style, language: language
        )
        revertButton = NSButton(title: ChangeMarkerPresentation.revertButtonTitle, target: nil, action: nil)
        revertButton.isEnabled = canRevert
        super.init(nibName: nil, bundle: nil)
        revertButton.target = self
        revertButton.action = #selector(revert(_:))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        addChild(diffViewController)
        let diffView = diffViewController.view
        diffView.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: ChangeMarkerPresentation.popoverTitle)
        titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        revertButton.bezelStyle = .push
        revertButton.controlSize = .small
        revertButton.setAccessibilityIdentifier(Self.revertButtonIdentifier)
        revertButton.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let view = NSView()
        // 読む順（上から下）に入れる
        view.addSubview(diffView)
        view.addSubview(separator)
        view.addSubview(titleLabel)
        view.addSubview(revertButton)
        NSLayoutConstraint.activate([
            diffView.topAnchor.constraint(equalTo: view.topAnchor),
            diffView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            diffView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            diffView.heightAnchor.constraint(equalToConstant: diffHeight),
            separator.topAnchor.constraint(equalTo: diffView.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: revertButton.centerYAnchor),
            revertButton.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),
            revertButton.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            revertButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            revertButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
            view.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityLabel(ChangeMarkerPresentation.popoverTitle)
        view.setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
        self.view = view
    }

    /// 差分の部分の高さ。行の数に合わせ、上限で止める（横のスクローラの分を足す）
    private var diffHeight: CGFloat {
        let rowCount = max(diffViewController.rows.rows.count, 1)
        let scroller = NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy)
        return min(CGFloat(rowCount) * diffViewController.renderContext.rowHeight, Self.maximumDiffHeight) + scroller
    }

    @objc func revert(_ sender: Any?) {
        onRevert(marker)
    }
}

/// VoiceOver のローター「変更」（T50。NFR-09）。エディタの本文の変更マーカーを順に移る。
///
/// 印はガターの飾りで VoiceOver の要素にしないので、ローターで本文の範囲として読めるようにする。項目の範囲は
/// 追加と変更ではその行、削除では境界の位置（長さ 0）
final class ChangeMarkerRotor: NSObject, NSAccessibilityCustomRotorItemSearchDelegate {
    private weak var textView: CodeTextView?
    private let markers: @MainActor () -> [ChangeMarker]

    init(textView: CodeTextView, markers: @escaping @MainActor () -> [ChangeMarker]) {
        self.textView = textView
        self.markers = markers
    }

    func makeRotor() -> NSAccessibilityCustomRotor {
        NSAccessibilityCustomRotor(label: ChangeMarkerPresentation.rotorLabel, itemSearchDelegate: self)
    }

    func rotor(
        _ rotor: NSAccessibilityCustomRotor, resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters
    ) -> NSAccessibilityCustomRotor.ItemResult? {
        guard let textView, let lineIndex = textView.document?.lineIndex else { return nil }
        let markers = markers()
        let current = searchParameters.currentItem?.targetRange.location
        let ranges = markers.map { Self.targetRange(of: $0, in: lineIndex) }
        let index: Int?
        switch searchParameters.searchDirection {
        case .next:
            index = current.map { location in ranges.firstIndex { $0.location > location } } ?? (ranges.isEmpty ? nil : 0)
        case .previous:
            index = current.map { location in ranges.lastIndex { $0.location < location } } ?? ranges.indices.last
        @unknown default:
            index = nil
        }
        guard let index else { return nil }
        let result = NSAccessibilityCustomRotor.ItemResult(targetElement: textView)
        result.targetRange = ranges[index]
        result.customLabel = ChangeMarkerPresentation.description(of: markers[index], lineCount: lineIndex.lineCount)
        return result
    }

    /// 印の本文の範囲（UTF-16）
    nonisolated static func targetRange(of marker: ChangeMarker, in lineIndex: LineIndex) -> NSRange {
        func start(_ line: Int) -> Int {
            line < lineIndex.lineCount ? lineIndex.lineStart(line) : lineIndex.utf16Length
        }
        let lower = start(marker.lines.lowerBound)
        let upper = marker.kind == .deleted ? lower : max(start(marker.lines.upperBound), lower)
        return NSRange(location: lower, length: upper - lower)
    }
}
