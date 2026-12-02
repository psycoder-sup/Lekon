import SwiftUI
import AppKit

/// The main window's ivory-and-terracotta palette. Light values come from the Tauri prototype's style.css; dark values are warm counterparts of the same roles.
enum Theme {
    static let canvas = adaptive(light: 0xFBF6EA, dark: 0x1E1915)
    static let sidebar = adaptive(light: 0xF4EAD3, dark: 0x27201A)
    static let card = adaptive(light: 0xFFFDF7, dark: 0x2B241E)
    static let raised = adaptive(light: 0xFFFFFF, dark: 0x352C25)
    static let line = adaptive(light: 0xE8DCC2, dark: 0x3E342B)
    static let lineStrong = adaptive(light: 0xDCCBA8, dark: 0x54473B)
    static let ink = adaptive(light: 0x3F2A1D, dark: 0xF2E7D8)
    static let inkSoft = adaptive(light: 0x7D6552, dark: 0xA9957F)
    static let check = adaptive(light: 0xB9A284, dark: 0x7E6B57)
    static let terra = adaptive(light: 0xC4602F, dark: 0xCF6A38)
    static let terraSoft = adaptive(light: 0xF3DCCD, dark: 0x45291C)
    static let terraLine = adaptive(light: 0xE7C2AB, dark: 0x6E4029)
    static let warn = adaptive(light: 0xB5562A, dark: 0xE79466)
    static let hover = adaptive(light: 0x3F2A1D, dark: 0xF2E7D8, alpha: 0.06)

    private static func adaptive(light: UInt32, dark: UInt32, alpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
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
                .foregroundStyle(on ? Theme.warn : Theme.ink)
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(on ? Theme.terraSoft : hovering || configuration.isPressed ? Theme.raised : Theme.canvas, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(on ? Theme.terraLine : Theme.line))
                .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .onHover { hovering = $0 }
        }
    }
}

struct Banner<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.foregroundStyle(Theme.warn)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.terraSoft, in: RoundedRectangle(cornerRadius: 9))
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
            Text(title).font(.system(size: 26, weight: .bold)).tracking(-0.26).foregroundStyle(Theme.ink)
            Spacer()
            if let aside { Text(aside).foregroundStyle(Theme.inkSoft) }
        }
    }
}
