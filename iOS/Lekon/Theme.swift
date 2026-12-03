import SwiftUI
import UIKit
import LekonMobile

/// The Mac main window's ivory-and-terracotta palette (`LekonMobile.Palette`), resolved per trait so light and dark mode follow the system.
enum Theme {
    static let canvas = Color(Palette.canvas)
    static let grouped = Color(Palette.grouped)
    static let card = Color(Palette.card)
    static let raised = Color(Palette.raised)
    static let line = Color(Palette.line)
    static let ink = Color(Palette.ink)
    static let inkSoft = Color(Palette.inkSoft)
    static let check = Color(Palette.check)
    static let accentFill = Color(Palette.accentFill)
    static let accentText = Color(Palette.accentText)
    static let accentSoft = Color(Palette.accentSoft)
    static let onAccent = Color(Palette.onAccent)

    /// Navigation and tab bars are UIKit, so their text takes the palette through appearance proxies. Their backgrounds stay the system's.
    @MainActor static func applyBarAppearance() {
        let ink = UIColor(Palette.ink)
        UINavigationBar.appearance().titleTextAttributes = [.foregroundColor: ink]
        UINavigationBar.appearance().largeTitleTextAttributes = [.foregroundColor: ink]
        UITabBar.appearance().unselectedItemTintColor = UIColor(Palette.inkSoft)
    }
}

extension UIColor {
    convenience init(_ swatch: Swatch) {
        self.init { traits in
            let hex = traits.userInterfaceStyle == .dark ? swatch.dark : swatch.light
            return UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

extension Color {
    init(_ swatch: Swatch) { self.init(uiColor: UIColor(swatch)) }
}

/// A rounded terracotta-or-ivory pill, the iPhone version of the Mac's pill buttons.
struct PillButtonStyle: ButtonStyle {
    var on = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(on ? Theme.accentText : Theme.ink)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(on ? Theme.accentSoft : Theme.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(on ? Theme.accentSoft : Theme.line))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// Warm list chrome shared by every screen.
extension View {
    func lekonList() -> some View {
        scrollContentBackground(.hidden)
            .background(Theme.canvas)
            .listRowSeparatorTint(Theme.line)
    }

    func lekonRow() -> some View { listRowBackground(Theme.card) }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            Text(message).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark") }.accessibilityLabel("Dismiss error")
        }
        .font(.subheadline)
        .foregroundStyle(Theme.accentText)
        .padding(12)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal)
        .accessibilityIdentifier("error.banner")
    }
}

/// An icon and a word, closer together than `Label` puts them, for pills and row details.
struct IconText: View {
    let text: String
    let symbol: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).imageScale(.small).accessibilityHidden(true)
            Text(text)
        }
    }
}
