import AppKit
import SwiftUI

/// App chrome colors; terminal cells/ANSI colors and remote desktops use their own palettes.
/// Use the native tokens for AppKit rather than converting a resolved SwiftUI color back.
enum PanelPalette {
    enum Native {
        static let surface = adaptive(light: 0xf7f7fa, dark: 0x262628)
        static let listing = adaptive(light: 0xf0eff4, dark: 0x212125)
        static let field = adaptive(light: 0xffffff, dark: 0x212125)
        static let ink = adaptive(light: 0x26232e, dark: 0xece9ee)
        static let muted = adaptive(light: 0x5d5768, dark: 0xb9b5bf)
        static let track = adaptive(light: 0xd4d0dd, dark: 0x3b3a40)
        static let accent = adaptive(light: 0x5e448e, dark: 0xb8a7d9)
        static let selected = adaptive(light: 0xe8e0f4, dark: 0x3b334b)
        static let good = adaptive(light: 0x266854, dark: 0x87cbb0)
        static let warning = adaptive(light: 0x805013, dark: 0xf2cb8e)
        static let error = adaptive(light: 0xa13035, dark: 0xf6a49c)
        static let info = adaptive(light: 0x2d607f, dark: 0x97bfd9)
        static let syntaxKey = adaptive(light: 0x215a82, dark: 0x9ecff2)
        static let syntaxComment = adaptive(light: 0x625c6f, dark: 0xa1a4b2)

        static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
            let lightColor = rgb(light), darkColor = rgb(dark)
            return NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
            }
        }

        private static func rgb(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
    }

    static let surface = Color(nsColor: Native.surface)
    static let listing = Color(nsColor: Native.listing)
    static let field = Color(nsColor: Native.field)
    static let ink = Color(nsColor: Native.ink)
    static let muted = Color(nsColor: Native.muted)
    static let track = Color(nsColor: Native.track)
    static let accent = Color(nsColor: Native.accent)
    static let selected = Color(nsColor: Native.selected)
    static let good = Color(nsColor: Native.good)
    static let warning = Color(nsColor: Native.warning)
    static let error = Color(nsColor: Native.error)
    static let info = Color(nsColor: Native.info)

    static let raised = adaptive(light: 0xfdfcfe, dark: 0x2d2d30)
    static let toolbar = adaptive(light: 0xeceaf1, dark: 0x2b2b2e)
    static let hover = adaptive(light: 0xe7e3ee, dark: 0x35343a)
    static let dim = adaptive(light: 0x655f70, dark: 0xa8a4af)
    static let edge = adaptive(light: 0xb4acbf, dark: 0x514b58)
    static var border: Color { edge }
    static let copper = adaptive(light: 0x903e24, dark: 0xf39c75)
    static let copperInk = adaptive(light: 0x773822, dark: 0xedc6b4)
    static let copperFill = adaptive(light: 0xf5e4da, dark: 0x3d322e)
    static let goodBadgeFill = adaptive(light: 0xdcefe8, dark: 0x2d443e)
    static let infoBadgeFill = adaptive(light: 0xdcebf7, dark: 0x303e50)
    static let primaryAction = adaptive(light: 0xe4d9f4, dark: 0x524261)
    static let primaryActionHover = adaptive(light: 0xd9c9ee, dark: 0x69567c)
    static let action = adaptive(light: 0xefedf4, dark: 0x2f2d34)
    static let actionHover = adaptive(light: 0xe5e1ee, dark: 0x403c48)
    static let popup = adaptive(light: 0xfdfcfe, dark: 0x2d2b31)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: Native.adaptive(light: light, dark: dark))
    }
}
