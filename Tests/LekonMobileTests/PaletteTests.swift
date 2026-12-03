import Foundation
import Testing
@testable import LekonMobile

/// Every text and control colour pair the iPhone screens draw, checked in both appearances with the WCAG 2 contrast ratio.
@Suite struct PaletteTests {
    struct Pair: CustomStringConvertible, Sendable {
        let name: String
        let front: Swatch
        let back: Swatch
        let minimum: Double
        var description: String { name }
    }

    private static let text = 4.5
    private static let control = 3.0

    static let pairs: [Pair] = [
        Pair(name: "ink on canvas", front: Palette.ink, back: Palette.canvas, minimum: text),
        Pair(name: "ink on card", front: Palette.ink, back: Palette.card, minimum: text),
        Pair(name: "ink on grouped background", front: Palette.ink, back: Palette.grouped, minimum: text),
        Pair(name: "soft ink on canvas", front: Palette.inkSoft, back: Palette.canvas, minimum: text),
        Pair(name: "soft ink on card", front: Palette.inkSoft, back: Palette.card, minimum: text),
        Pair(name: "capture button and tab tint", front: Palette.onAccent, back: Palette.accentFill, minimum: text),
        Pair(name: "due and carried text on card", front: Palette.accentText, back: Palette.card, minimum: text),
        Pair(name: "Today pill and banner text", front: Palette.accentText, back: Palette.accentSoft, minimum: text),
        Pair(name: "accent text on canvas", front: Palette.accentText, back: Palette.canvas, minimum: text),
        Pair(name: "unchecked completion ring on card", front: Palette.check, back: Palette.card, minimum: control),
        Pair(name: "done completion ring on card", front: Palette.accentFill, back: Palette.card, minimum: control),
    ]

    @Test(arguments: pairs)
    func meetsContrast(_ pair: Pair) {
        for (appearance, front, back) in [("light", pair.front.light, pair.back.light), ("dark", pair.front.dark, pair.back.dark)] {
            let ratio = Self.contrast(front, back)
            #expect(ratio >= pair.minimum, "\(pair.name), \(appearance): \(ratio) < \(pair.minimum)")
        }
    }

    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let c = Double(hex >> shift & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
}
