import AppKit
@testable import MiketaReviewer
import SyntaxKit
import Testing

/// シンタックスハイライトの配色（設計書 8.3 の「テーマ」。仕様 NFR-09）。
@MainActor
struct SyntaxThemeTests {
    private let theme = SyntaxTheme.standard

    // MARK: - コントラスト

    /// すべての種別と外観の区分で、本文の背景に対するコントラスト比が目標を満たす
    /// （通常は 4.5:1 以上、「コントラストを上げる」は 7:1 以上。WCAG 2 の計算）
    @Test(arguments: SyntaxTheme.Variant.allCases)
    func contrastAgainstTheTextBackground(variant: SyntaxTheme.Variant) throws {
        let background = try Self.textBackground(isDark: variant.isDark)
        let minimum = variant.increasesContrast ? 7.0 : 4.5
        var lines: [String] = []
        for kind in TokenKind.allCases {
            guard let rgb = theme.rgb(for: kind, in: variant) else { continue }
            let ratio = ColorContrast.ratio(rgb, background)
            lines.append("\(kind.rawValue) \(String(format: "#%06X", rgb)) \(String(format: "%.2f", ratio))")
            #expect(ratio >= minimum, "\(kind.rawValue) のコントラスト比 \(ratio) が \(minimum) を下回る（\(variant)）")
        }
        print("SyntaxThemeTests \(variant) background \(String(format: "#%06X", background)): " + lines.joined(separator: ", "))
    }

    /// 本文の色（塗らない種別）も目標を満たす
    @Test(arguments: [false, true])
    func plainTextContrast(isDark: Bool) throws {
        let background = try Self.textBackground(isDark: isDark)
        let text = try Self.resolve(NSColor.textColor, isDark: isDark)
        #expect(ColorContrast.ratio(text, background) >= 7)
    }

    /// WCAG の計算を既知の値で確かめる
    @Test func contrastFormula() {
        #expect(abs(ColorContrast.ratio(0x000000, 0xFFFFFF) - 21) < 0.001)
        #expect(abs(ColorContrast.ratio(0xFFFFFF, 0xFFFFFF) - 1) < 0.001)
        #expect(abs(ColorContrast.ratio(0x777777, 0xFFFFFF) - 4.48) < 0.01)
    }

    // MARK: - 外観への追従

    /// 動的な色は、描くときの外観で値が変わる（ライト／ダーク）
    @Test func colorsFollowTheAppearance() throws {
        let keyword = try #require(theme.color(for: .keyword))
        let light = try Self.resolve(keyword, isDark: false)
        let dark = try Self.resolve(keyword, isDark: true)
        #expect(light == theme.rgb(for: .keyword, in: .light))
        #expect(dark == theme.rgb(for: .keyword, in: .dark))
        #expect(light != dark)
    }

    /// 「コントラストを上げる」の設定を読んで、その値を返す。システムの設定は変えられないので、読む関数を差し替える
    @Test func colorsFollowIncreasedContrast() throws {
        let swatch = SyntaxTheme.Palette.string
        let increased = SyntaxTheme(swatches: [.string: swatch], increasesContrast: { true })
        let normal = SyntaxTheme(swatches: [.string: swatch], increasesContrast: { false })
        let increasedColor = try #require(increased.color(for: .string))
        let normalColor = try #require(normal.color(for: .string))
        #expect(try Self.resolve(increasedColor, isDark: false) == swatch.lightIncreasedContrast)
        #expect(try Self.resolve(increasedColor, isDark: true) == swatch.darkIncreasedContrast)
        #expect(try Self.resolve(normalColor, isDark: false) == swatch.light)
        #expect(try Self.resolve(normalColor, isDark: true) == swatch.dark)
    }

    @Test func variantFromTheAppearance() throws {
        let aqua = try #require(NSAppearance(named: .aqua))
        let darkAqua = try #require(NSAppearance(named: .darkAqua))
        #expect(SyntaxTheme.Variant(appearance: aqua, increasesContrast: false) == .light)
        #expect(SyntaxTheme.Variant(appearance: darkAqua, increasesContrast: false) == .dark)
        #expect(SyntaxTheme.Variant(appearance: aqua, increasesContrast: true) == .lightIncreasedContrast)
        #expect(SyntaxTheme.Variant(appearance: darkAqua, increasesContrast: true) == .darkIncreasedContrast)
    }

    /// 変数、演算子、句読点は塗らず、それ以外の種別はすべて色を持つ
    @Test func plainKinds() {
        let plain: Set<TokenKind> = [.variable, .operator, .punctuation]
        for kind in TokenKind.allCases {
            #expect((theme.color(for: kind) == nil) == plain.contains(kind), "\(kind.rawValue)")
        }
    }

    // MARK: - 補助

    /// 本文の背景（`textBackgroundColor`）の値
    static func textBackground(isDark: Bool) throws -> UInt32 {
        try resolve(NSColor.textBackgroundColor, isDark: isDark)
    }

    /// 外観の中で色を sRGB の 0xRRGGBB にする
    static func resolve(_ color: NSColor, isDark: Bool) throws -> UInt32 {
        let appearance = try #require(NSAppearance(named: isDark ? .darkAqua : .aqua))
        var result: UInt32?
        appearance.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.sRGB).map(ColorContrast.rgb)
        }
        return try #require(result)
    }
}

/// WCAG 2 のコントラスト比
enum ColorContrast {
    static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func luminance(_ rgb: UInt32) -> Double {
        func linear(_ component: UInt32) -> Double {
            let value = Double(component) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear((rgb >> 16) & 0xFF) + 0.7152 * linear((rgb >> 8) & 0xFF) + 0.0722 * linear(rgb & 0xFF)
    }

    /// sRGB の色を 0xRRGGBB にする（アルファは無視する）
    static func rgb(_ color: NSColor) -> UInt32 {
        func component(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return component(color.redComponent) << 16 | component(color.greenComponent) << 8 | component(color.blueComponent)
    }
}
