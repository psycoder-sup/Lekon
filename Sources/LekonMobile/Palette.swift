/// One colour in light and dark appearances, as sRGB hex.
public struct Swatch: Sendable, Equatable {
    public let light: UInt32
    public let dark: UInt32
    public init(light: UInt32, dark: UInt32) { self.light = light; self.dark = dark }
}

/// The iPhone app's ivory-and-terracotta palette. The values are the Mac main window's (Sources/LekonApp/Theme.swift),
/// which come from the Tauri prototype, so both apps read as one product. `PaletteTests` checks the same contrast pairs.
public enum Palette {
    public static let canvas = Swatch(light: 0xFBF6EA, dark: 0x1E1915)
    public static let grouped = Swatch(light: 0xF4EAD3, dark: 0x27201A)
    public static let card = Swatch(light: 0xFFFDF7, dark: 0x2B241E)
    public static let raised = Swatch(light: 0xFFFFFF, dark: 0x352C25)
    public static let line = Swatch(light: 0xE8DCC2, dark: 0x3E342B)
    public static let ink = Swatch(light: 0x3F2A1D, dark: 0xF2E7D8)
    public static let inkSoft = Swatch(light: 0x7D6552, dark: 0xA9957F)
    public static let check = Swatch(light: 0xA68963, dark: 0x806D58)
    public static let accentFill = Swatch(light: 0xB95B2C, dark: 0xB95B2D)
    public static let accentText = Swatch(light: 0x9E4B25, dark: 0xE79466)
    public static let accentSoft = Swatch(light: 0xF3DCCD, dark: 0x45291C)
    public static let onAccent = Swatch(light: 0xFFFFFF, dark: 0xFFFFFF)
}
