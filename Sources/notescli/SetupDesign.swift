import AppKit
import SwiftUI

// Keep the workspace close to the Mac's standard 13-point controls. The
// button frames and list hit areas are independent of the type sizes.
enum SetupType {
    static let title = Font.system(size: 23, weight: .semibold)
    static let section = Font.system(size: 15, weight: .semibold)
    static let rowTitle = Font.system(size: 14, weight: .semibold)
    static let label = Font.system(size: 13, weight: .medium)
    static let body = Font.system(size: 13)
    static let reading = Font.system(size: 14)
    static let caption = Font.system(size: 12)
    static let sidebarGroup = Font.system(size: 11.5, weight: .medium)
}

private struct SetupIconKey: EnvironmentKey { static let defaultValue: NSImage? = nil }
extension EnvironmentValues {
    var setupIcon: NSImage? {
        get { self[SetupIconKey.self] }
        set { self[SetupIconKey.self] = newValue }
    }
}

extension Color {
    init(rgb: Int, alpha: Double = 1) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255, opacity: alpha)
    }
}

struct Ink {
    let dark: Bool
    init(_ appearance: ColorScheme) { dark = appearance == .dark }
    var desk: Color { Color(rgb: dark ? 0x232426 : 0xFFFFFF) }
    var sidebar: Color { Color(rgb: dark ? 0x191A1C : 0xF9F9FA) }
    var face: Color { Color(rgb: dark ? 0xF5F5F6 : 0x1F2023) }
    var body: Color { Color(rgb: dark ? 0xC4C5C9 : 0x55565B) }
    var quiet: Color { Color(rgb: dark ? 0xA5A7AD : 0x686970) }
    var faint: Color { face.opacity(dark ? 0.075 : 0.055) }
    var rule: Color { face.opacity(dark ? 0.125 : 0.115) }
    var gold: Color { Color(rgb: dark ? 0xFFD24B : 0xFFCD32) }
    var accent: Color { Color(rgb: dark ? 0xFFD155 : 0x965C01) }
    var selected: Color { Color(rgb: dark ? 0x353639 : 0xEAEAEC) }
    var green: Color { Color(rgb: dark ? 0x69D793 : 0x187040) }
    var red: Color { Color(rgb: dark ? 0xFF8177 : 0xC82F29) }
}

@MainActor enum Artwork {
    // Setup runs as Contents/Helpers/notescli. Bundle.main may refer to the
    // helper, the standalone command or the test runner instead of the app.
    static func load(_ name: String) -> NSImage? {
        let embedded = Bundle.main.executableURL.flatMap(SetupOperations.embeddedApp)
        #if DEBUG
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if embedded == nil, let image = NSImage(contentsOf: root.appendingPathComponent("packaging/macos/\(name).png")) { return image }
        #endif
        return (embedded ?? HostInstallation.sourceApp).flatMap {
            NSImage(contentsOf: $0.appendingPathComponent("Contents/Resources/\(name).png"))
        }
    }
    static let day = load("day")
    static let dusk = load("dusk")
}

struct Mark: View {
    let side: CGFloat
    @Environment(\.setupIcon) var icon
    var body: some View {
        Group {
            if let icon { Image(nsImage: icon).resizable().interpolation(.high) }
            else { Image(systemName: "note.text").resizable().scaledToFit().foregroundStyle(.yellow).padding(5) }
        }.frame(width: side, height: side).accessibilityHidden(true)
    }
}

struct Landscape: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        GeometryReader { geo in
            if let scene = scheme == .dark ? Artwork.dusk : Artwork.day {
                Image(nsImage: scene).resizable().interpolation(.high)
                    .scaledToFill().frame(width: geo.size.width, height: geo.size.height).clipped()
            } else { Color(rgb: scheme == .dark ? 0x233444 : 0x6488A0) }
        }.accessibilityHidden(true)
    }
}

enum ButtonTone { case main, mild, quiet, remove, navigation, plain }

struct Press: ButtonStyle {
    @Environment(\.colorScheme) var scheme
    @Environment(\.isEnabled) var enabled
    @Environment(\.accessibilityReduceMotion) var less
    @State private var hover = false
    var tone: ButtonTone
    var small = false

    func makeBody(configuration c: Configuration) -> some View {
        let ink = Ink(scheme)
        let main = tone == .main || tone == .remove
        let flat = tone == .plain || tone == .navigation
        let h: CGFloat = small ? 30 : 39
        let fill: Color = switch tone {
        case .main: ink.gold
        case .remove: Color(rgb: 0xC53B30)
        case .mild: ink.faint
        default: Color.clear
        }
        let front: Color = switch tone {
        case .main: Color(rgb: 0x281E05)
        case .remove: Color.white
        case .quiet: ink.body
        case .navigation, .plain: ink.face
        case .mild: ink.face
        }
        let shape = RoundedRectangle(cornerRadius: flat ? 7 : small ? 8 : 11, style: .continuous)
        c.label
            .font(.system(size: small ? 12 : 13, weight: main ? .semibold : .medium))
            .foregroundStyle(front)
            .padding(.horizontal, flat ? 0 : small ? 12 : main ? 19 : 16)
            .frame(height: flat ? nil : h)
            .background {
                shape.fill(fill)
                if enabled && (hover || c.isPressed) {
                    shape.fill((main ? Color.black : ink.face).opacity(c.isPressed ? 0.13 : 0.055))
                }
            }
            .overlay {
                if main { shape.strokeBorder(.white.opacity(ink.dark ? 0.15 : 0.22), lineWidth: 0.6) }
            }
            .contentShape(shape).opacity(enabled ? 1 : 0.47)
            .scaleEffect(!less && c.isPressed && !flat ? 0.985 : 1)
            .animation(less ? nil : .easeOut(duration: 0.115), value: c.isPressed)
            .onHover { hover = $0 }
    }
}

struct Action: View {
    let name: String
    let symbol: String?
    let tone: ButtonTone
    let small: Bool
    let run: () -> Void
    init(_ name: String, _ symbol: String? = nil, _ tone: ButtonTone = .mild, small: Bool = false, run: @escaping () -> Void) {
        self.name = name; self.symbol = symbol; self.tone = tone; self.small = small; self.run = run
    }
    var body: some View {
        Button(action: run) {
            HStack(spacing: 7) {
                if let symbol, symbol != "arrow.up.right" {
                    Image(systemName: symbol).font(.system(size: small ? 12 : 13, weight: .medium))
                }
                Text(name).fixedSize()
                if symbol == "arrow.up.right" { Image(systemName: "arrow.up.right").font(.system(size: 12, weight: .bold)) }
            }
        }.buttonStyle(Press(tone: tone, small: small)).accessibilityLabel(name)
    }
}

struct Line: View {
    @Environment(\.colorScheme) var scheme
    var body: some View { Ink(scheme).rule.frame(height: 1).accessibilityHidden(true) }
}

struct Heading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(SetupType.title).tracking(-0.28)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
}

struct Subhead: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(SetupType.section).tracking(-0.1)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
}

struct Detail: View {
    @Environment(\.colorScheme) var scheme
    let content: String
    let font: Font
    init(_ content: String, _ font: Font = SetupType.body) { self.content = content; self.font = font }
    var body: some View {
        Text(content).font(font).lineSpacing(3)
            .foregroundStyle(Ink(scheme).body).fixedSize(horizontal: false, vertical: true)
    }
}

struct ExpandLabel: View {
    @Environment(\.colorScheme) var scheme
    var title: String
    var open: Bool
    var run: () -> Void
    var body: some View {
        Button(action: run) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 13).foregroundStyle(Ink(scheme).quiet)
                Text(title).font(SetupType.label)
                Spacer()
            }.frame(minHeight: 34).padding(.horizontal, 5).contentShape(Rectangle())
        }.buttonStyle(Press(tone: .plain)).padding(.horizontal, -5)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
    }
}

struct Hint: View {
    @Environment(\.colorScheme) var scheme
    var text: String
    var isSuccess = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: isSuccess ? "checkmark.circle.fill" : "info.circle")
                .foregroundStyle(isSuccess ? Ink(scheme).green : Ink(scheme).accent)
            Text(text).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }.font(SetupType.body).accessibilityElement(children: .combine)
    }
}
