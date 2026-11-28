import SwiftUI
import SkyRayCore

/// "Update the app" (3.1.0, the operator's design): a small frosted capsule with a blue arrow badge in the navigation bar's
/// leading corner — the app's name stays in the middle — shown while the App Store carries a newer version (the box's word in
/// its last answer, X-Etha-App-Latest, or the lowest version the service still takes). One tap: the App Store. Its text is the
/// short form (`update.app.short`: in Russian one word, or the capsule would push the app's name aside); a screen reader says
/// the whole phrase.
struct UpdatePill: View {
    var body: some View {
        Button {
            if let u = URL(string: Etha.appStoreURL) { UIApplication.shared.open(u) }
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(LinearGradient(colors: [Color(red: 0x8C / 255, green: 0xC0 / 255, blue: 0xFF / 255), .primaryBlueFixed],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                    DownArrow()
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                        .frame(width: 12, height: 12)
                }
                .frame(width: 20, height: 20)
                Text(L("update.app.short"))
                    .font(AppFont.link)
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.leading, 6)
            .padding(.trailing, 14)
            .frame(height: 32)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
        }
        .accessibilityLabel(Text(L("update.app")))
    }
}

/// The menu button (3.1.0): three lines, the last one short, in a frosted square — in the settings gear's place; it opens
/// the same Settings.
struct MenuGlyph: View {
    var body: some View {
        ThreeLines()
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: 22, height: 22)
            .flipsForRightToLeftLayoutDirection(true)
            .frame(width: 36, height: 36)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
    }
}

/// An arrow pointing down, drawn in a 12-point box.
private struct DownArrow: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 12
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var p = Path()
        p.move(to: pt(6, 1.8)); p.addLine(to: pt(6, 9.8))
        p.move(to: pt(2.8, 6.6)); p.addLine(to: pt(6, 9.8)); p.addLine(to: pt(9.2, 6.6))
        return p
    }
}

/// Three lines in a 22-point box, the last one short.
private struct ThreeLines: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 22
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var p = Path()
        p.move(to: pt(4, 6.5)); p.addLine(to: pt(18, 6.5))
        p.move(to: pt(4, 11)); p.addLine(to: pt(18, 11))
        p.move(to: pt(4, 15.5)); p.addLine(to: pt(12.5, 15.5))
        return p
    }
}

extension Color {
    /// etha_blue as a fixed colour (the asset "primary" is the same value; the badge's gradient needs a literal end).
    static let primaryBlueFixed = Color(red: 0x3B / 255, green: 0x82 / 255, blue: 0xF6 / 255)
}
