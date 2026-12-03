import AppKit
import SyntaxKit

/// トークン種別から色への対応（設計書 8.3 の「テーマ」。仕様 ED-02、NFR-09）。
///
/// エディタに依存しない。差分ビューアと会話のコードブロックも同じテーマを使う。
///
/// - 色は `standard` の表の 1 か所で決める。種別をいくつかの色の組（`Swatch`）にまとめ、組ごとにライト、ダーク、
///   それぞれの「コントラストを上げる」の 4 つの値を持つ。配色は Xcode の既定のテーマに近づける
/// - `color(for:)` は外観で解決される動的な色を返す。textStorage に入れた色は、描くときにビューの外観で解決される
///   ので、外観を切り替えても塗り直さなくてよい（設計書 8.1）
/// - 変数、演算子、句読点は塗らない（nil。本文の色のまま）
/// - 本文の背景（`NSColor.textBackgroundColor`）に対するコントラスト比を、通常は 4.5:1 以上、
///   「コントラストを上げる」は 7:1 以上にする（`SyntaxThemeTests` で確かめる）
struct SyntaxTheme {
    /// 色の値を選ぶ外観の区分
    nonisolated enum Variant: CaseIterable, Hashable, Sendable {
        case light
        case dark
        case lightIncreasedContrast
        case darkIncreasedContrast

        init(isDark: Bool, increasesContrast: Bool) {
            switch (isDark, increasesContrast) {
            case (false, false): self = .light
            case (true, false): self = .dark
            case (false, true): self = .lightIncreasedContrast
            case (true, true): self = .darkIncreasedContrast
            }
        }

        /// 描くときの外観から決める。
        ///
        /// システムの「コントラストを上げる」が切れているとき、high contrast の名前で作った外観は通常の外観に
        /// 置き換わる（macOS 27.2 で確認）。そのため、外観の名前に加えてシステムの設定（`increasesContrast`）も見る。
        init(appearance: NSAppearance, increasesContrast: Bool) {
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            self.init(isDark: isDark, increasesContrast: increasesContrast || Self.highContrastNames.contains(appearance.name))
        }

        private static let highContrastNames: Set<NSAppearance.Name> = [
            .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            .accessibilityHighContrastVibrantLight, .accessibilityHighContrastVibrantDark,
        ]

        var isDark: Bool { self == .dark || self == .darkIncreasedContrast }
        var increasesContrast: Bool { self == .lightIncreasedContrast || self == .darkIncreasedContrast }
    }

    /// 1 つの色の、外観ごとの値（0xRRGGBB、sRGB）
    nonisolated struct Swatch: Hashable, Sendable {
        var light: UInt32
        var dark: UInt32
        var lightIncreasedContrast: UInt32
        var darkIncreasedContrast: UInt32

        func value(in variant: Variant) -> UInt32 {
            switch variant {
            case .light: light
            case .dark: dark
            case .lightIncreasedContrast: lightIncreasedContrast
            case .darkIncreasedContrast: darkIncreasedContrast
            }
        }
    }

    /// 種別ごとの色の組。表にない種別は塗らない
    let swatches: [TokenKind: Swatch]
    /// 種別ごとの動的な色（作るのは 1 回だけ）
    private let colors: [TokenKind: NSColor]

    /// - Parameter increasesContrast: システムの「コントラストを上げる」。描くたびに読む
    init(swatches: [TokenKind: Swatch],
         increasesContrast: @escaping @Sendable () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }) {
        self.swatches = swatches
        // 同じ組の種別は同じ色のオブジェクトにする。外観ごとの色は先に作っておき、解決（描くたびに呼ばれる）では
        // 選ぶだけにする
        var bySwatch: [Swatch: NSColor] = [:]
        for swatch in Set(swatches.values) {
            let resolved = Dictionary(uniqueKeysWithValues: Variant.allCases.map { ($0, SyntaxTheme.color(rgb: swatch.value(in: $0))) })
            bySwatch[swatch] = NSColor(name: nil) { appearance in
                resolved[Variant(appearance: appearance, increasesContrast: increasesContrast())]!
            }
        }
        colors = swatches.mapValues { bySwatch[$0]! }
    }

    /// 種別の色。外観で解決される動的な色。nil なら本文の色（`NSColor.textColor`）のまま
    func color(for kind: TokenKind) -> NSColor? {
        colors[kind]
    }

    /// 外観の区分での種別の色の値（0xRRGGBB）。塗らない種別は nil
    func rgb(for kind: TokenKind, in variant: Variant) -> UInt32? {
        swatches[kind]?.value(in: variant)
    }

    nonisolated static func color(rgb: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

// MARK: - 標準のテーマ

extension SyntaxTheme {
    /// 色の組。値はライト、ダーク、ライトの「コントラストを上げる」、ダークの「コントラストを上げる」の順。
    /// 通常の 2 つは Xcode の既定のテーマ（Default (Light)／(Dark)）の色で、「コントラストを上げる」の 2 つは
    /// 同じ色相のまま、ライトは暗く、ダークは明るくしたもの
    enum Palette {
        static let comment = Swatch(light: 0x5D6C79, dark: 0x7F8C98, lightIncreasedContrast: 0x3F4A54, darkIncreasedContrast: 0xA6B1BC)
        static let keyword = Swatch(light: 0x9B2393, dark: 0xFF7AB2, lightIncreasedContrast: 0x7A1A73, darkIncreasedContrast: 0xFFA3CB)
        static let preprocessor = Swatch(light: 0x643820, dark: 0xFFA14F, lightIncreasedContrast: 0x4F2A16, darkIncreasedContrast: 0xFFBE85)
        static let string = Swatch(light: 0xC41A16, dark: 0xFF8170, lightIncreasedContrast: 0x9A1310, darkIncreasedContrast: 0xFFA899)
        static let number = Swatch(light: 0x1C00CF, dark: 0xD9C97C, lightIncreasedContrast: 0x1600A3, darkIncreasedContrast: 0xE8DCA3)
        static let url = Swatch(light: 0x0E0EFF, dark: 0x6699FF, lightIncreasedContrast: 0x0A0AB8, darkIncreasedContrast: 0x99BBFF)
        static let attribute = Swatch(light: 0x815F03, dark: 0xCC9768, lightIncreasedContrast: 0x5E4502, darkIncreasedContrast: 0xE0B994)
        static let type = Swatch(light: 0x3900A0, dark: 0xDABAFF, lightIncreasedContrast: 0x2C007D, darkIncreasedContrast: 0xE8D4FF)
        static let function = Swatch(light: 0x326D74, dark: 0x67B7A4, lightIncreasedContrast: 0x234E53, darkIncreasedContrast: 0x91D1C1)
        static let constant = Swatch(light: 0x6C36A9, dark: 0xB281EB, lightIncreasedContrast: 0x532985, darkIncreasedContrast: 0xCBA8F2)
        static let declaration = Swatch(light: 0x0B4F79, dark: 0x5DD8FF, lightIncreasedContrast: 0x083B5B, darkIncreasedContrast: 0x99E6FF)
    }

    /// 標準のテーマ。テーマの選択と設定は作らない
    static let standard = SyntaxTheme(swatches: [
        .comment: Palette.comment,
        .documentationComment: Palette.comment,
        .markupQuote: Palette.comment,
        .keyword: Palette.keyword,
        .builtinVariable: Palette.keyword,      // self、this（Xcode ではキーワード）
        .tag: Palette.keyword,
        .markupList: Palette.keyword,
        .preprocessor: Palette.preprocessor,
        .string: Palette.string,
        .regex: Palette.string,
        .character: Palette.number,             // Xcode では文字と数値が同じ色
        .stringEscape: Palette.number,
        .number: Palette.number,
        .markupRaw: Palette.number,
        .url: Palette.url,
        .markupLink: Palette.url,
        .attribute: Palette.attribute,
        .tagAttribute: Palette.attribute,
        .markupStrong: Palette.attribute,
        .markupEmphasis: Palette.attribute,
        .type: Palette.type,
        .namespace: Palette.type,
        .function: Palette.function,
        .property: Palette.function,
        .constant: Palette.constant,
        .label: Palette.constant,
        .markupHeading: Palette.declaration,
        // variable、operator、punctuation は塗らない
    ])
}
