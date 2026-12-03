import AppKit

/// 本文の体裁（フォントとタブ幅）。設定から作り、textStorage と入力の属性に当てる。
struct EditorTextStyle: Equatable {
    var font: NSFont
    /// タブ幅（スペースの数）
    var tabWidth: Int

    init(font: NSFont, tabWidth: Int) {
        self.font = font
        self.tabWidth = tabWidth
    }

    init(settings: EditorSettingsSnapshot) {
        self.init(font: settings.font.resolved(), tabWidth: settings.tabWidth)
    }

    /// スペース 1 つの幅
    var spaceWidth: CGFloat {
        (" " as NSString).size(withAttributes: [.font: font]).width
    }

    /// タブ幅を表す段落の体裁。タブストップを置かず、既定の間隔をタブ幅にする
    var paragraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = spaceWidth * CGFloat(tabWidth)
        return style
    }

    /// 本文と入力に当てる属性。文字色は外観に追従する `textColor`（ハイライトは T17 で上書きする）
    var typingAttributes: [NSAttributedString.Key: Any] {
        [.font: font, .paragraphStyle: paragraphStyle, .foregroundColor: NSColor.textColor]
    }

    /// textStorage 全体に体裁を当てる。属性だけの変化なので、文書の行頭の表やアンドゥの履歴は変わらない。
    ///
    /// 初めて当てるとき（`previous` が nil）は文字色も当てる。2 回目以降はフォントと段落だけを替え、
    /// ハイライトの色を残す。
    func apply(to textStorage: NSTextStorage, previous: EditorTextStyle?) {
        let whole = NSRange(location: 0, length: textStorage.length)
        textStorage.beginEditing()
        if previous == nil {
            textStorage.setAttributes(typingAttributes, range: whole)
        } else {
            textStorage.addAttributes([.font: font, .paragraphStyle: paragraphStyle], range: whole)
        }
        textStorage.endEditing()
    }
}
