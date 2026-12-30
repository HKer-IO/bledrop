import SwiftUI
import UIKit

/// The Android app's colours (`values/share_sheet.xml`, `values-night/share_sheet.xml`), so both
/// phones show a send the same way. Each follows the system's light or dark appearance.
enum Palette {
    static let surface = pair(0xFAFBFD, 0x141922)
    static let page = pair(0xEEF0F4, 0x0A0C11)
    static let ink = pair(0x16202E, 0xE6EAF2)
    static let inkSoft = pair(0x5B6472, 0xA3ACBB)
    static let line = pair(0xD5DAE1, 0x3A4354)
    static let blue = pair(0x1F4FD8, 0x9DB8FF)
    static let onBlue = pair(0xFFFFFF, 0x0B1B45)
    static let blueTint = pair(0xE8EEFB, 0x232F4D)
    static let row = pair(0xFFFFFF, 0x1B212C)
    static let warn = pair(0x9A3412, 0xFFB68A)
    static let ok = pair(0x1A7F4B, 0x7FD6A4)

    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? rgb(dark) : rgb(light) })
    }

    static func rgb(_ value: UInt32) -> UIColor {
        UIColor(
            red: CGFloat(value >> 16 & 0xFF) / 255,
            green: CGFloat(value >> 8 & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    /// A PC's colour from the hue of its key. See `pcColor`.
    static func pc(_ hue: Int) -> Color { Color(rgb(pcColor(hue))) }
}

/// Felt on the view that was touched, as Android's `View.feel`.
func feel(_ haptic: Haptic) {
    switch haptic {
    case .tap: UIImpactFeedbackGenerator(style: .light).impactOccurred()
    case .confirm: UINotificationFeedbackGenerator().notificationOccurred(.success)
    case .reject: UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}

/// Android's quiet and filled sheet buttons: 56 points tall, corners of 14.
struct SheetButtonStyle: ButtonStyle {
    var primary: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .medium))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 56)
            .padding(.horizontal, 12)
            .foregroundColor(primary ? Palette.onBlue : Palette.ink)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(primary ? Palette.blue : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(primary ? Color.clear : Palette.line, lineWidth: 1)
            )
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.38)
            .contentShape(Rectangle())
    }
}

/// A card: the row colour, a hairline, corners of 16.
struct CardBackground: ViewModifier {
    var radius: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Palette.row))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
    }
}

extension View {
    func card(radius: CGFloat = 16) -> some View { modifier(CardBackground(radius: radius)) }
}
