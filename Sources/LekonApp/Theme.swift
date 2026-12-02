import SwiftUI
import AppKit

/// One colour in light and dark appearances, as sRGB hex.
struct Swatch: Sendable {
    let light: UInt32
    let dark: UInt32
    var alpha: CGFloat = 1
}

/// The main window's ivory-and-terracotta palette. Light values come from the Tauri prototype's style.css; dark values are warm counterparts of the same roles.
/// Terracotta has two roles: `accentFill` sits behind white text and marks controls, `accentText` is terracotta text. Each is darkened from the prototype's
/// #C4602F only as far as `ThemeContrastTests` needs: 4.5:1 for text, 3:1 for controls.
enum Palette {
    static let canvas = Swatch(light: 0xFBF6EA, dark: 0x1E1915)
    static let sidebar = Swatch(light: 0xF4EAD3, dark: 0x27201A)
    static let card = Swatch(light: 0xFFFDF7, dark: 0x2B241E)
    static let raised = Swatch(light: 0xFFFFFF, dark: 0x352C25)
    static let line = Swatch(light: 0xE8DCC2, dark: 0x3E342B)
    static let lineStrong = Swatch(light: 0xDCCBA8, dark: 0x54473B)
    static let ink = Swatch(light: 0x3F2A1D, dark: 0xF2E7D8)
    static let inkSoft = Swatch(light: 0x7D6552, dark: 0xA9957F)
    static let check = Swatch(light: 0xA68963, dark: 0x806D58)
    static let accentFill = Swatch(light: 0xB95B2C, dark: 0xB95B2D)
    static let accentText = Swatch(light: 0x9E4B25, dark: 0xE79466)
    static let accentSoft = Swatch(light: 0xF3DCCD, dark: 0x45291C)
    static let accentLine = Swatch(light: 0xE7C2AB, dark: 0x6E4029)
    static let onAccent = Swatch(light: 0xFFFFFF, dark: 0xFFFFFF)
    static let hover = Swatch(light: 0x3F2A1D, dark: 0xF2E7D8, alpha: 0.06)
}

enum Theme {
    static let canvas = Color(Palette.canvas)
    static let sidebar = Color(Palette.sidebar)
    static let card = Color(Palette.card)
    static let raised = Color(Palette.raised)
    static let line = Color(Palette.line)
    static let lineStrong = Color(Palette.lineStrong)
    static let ink = Color(Palette.ink)
    static let inkSoft = Color(Palette.inkSoft)
    static let check = Color(Palette.check)
    static let accentFill = Color(Palette.accentFill)
    static let accentText = Color(Palette.accentText)
    static let accentSoft = Color(Palette.accentSoft)
    static let accentLine = Color(Palette.accentLine)
    static let onAccent = Color(Palette.onAccent)
    static let hover = Color(Palette.hover)
}

extension Color {
    init(_ swatch: Swatch) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? swatch.dark : swatch.light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: swatch.alpha)
        })
    }
}

struct PillButtonStyle: ButtonStyle {
    var on = false
    func makeBody(configuration: Configuration) -> some View { Pill(configuration: configuration, on: on) }

    private struct Pill: View {
        let configuration: Configuration
        let on: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(on ? Theme.accentText : Theme.ink)
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(on ? Theme.accentSoft : hovering || configuration.isPressed ? Theme.raised : Theme.canvas, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(on ? Theme.accentLine : Theme.line))
                .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .onHover { hovering = $0 }
        }
    }
}

struct Banner<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.foregroundStyle(Theme.accentText)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 9))
    }
}

struct CardRow: ViewModifier {
    @State private var hovering = false
    func body(content: Content) -> some View {
        content.padding(.horizontal, 12).padding(.vertical, 11)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(hovering ? Theme.lineStrong : Theme.line))
            .onHover { hovering = $0 }
    }
}

extension View {
    func cardRow() -> some View { modifier(CardRow()) }

    /// Hides the title only on macOS 26, where a toolbar spacer keeps the buttons trailing; the window keeps its title for the Window menu.
    @ViewBuilder func hidingToolbarTitle() -> some View {
        if #available(macOS 26, *) { toolbar(removing: .title) } else { self }
    }
}

struct PageTitle: View {
    let title: String
    var aside: String?
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 26, weight: .bold)).tracking(-0.26).foregroundStyle(Theme.ink).accessibilityIdentifier("page.title")
            Spacer()
            if let aside { Text(aside).foregroundStyle(Theme.inkSoft) }
        }
    }
}
