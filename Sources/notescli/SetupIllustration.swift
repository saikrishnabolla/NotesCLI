import SwiftUI

// The guide and the practice controls share one drawing. The arrow points to
// the actual control in the illustration, including at minimum window size.
private struct InkArrow: Shape {
    var left: Bool
    func path(in box: CGRect) -> Path {
        var p = Path()
        func v(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * box.width / 100, y: y * box.height / 100) }
        if left {
            p.move(to: v(4, 4))
            p.addCurve(to: v(96, 93), control1: v(9, 70), control2: v(40, 100))
            p.move(to: v(77, 79)); p.addQuadCurve(to: v(96, 93), control: v(86, 87))
            p.addQuadCurve(to: v(79, 105), control: v(86, 98))
        } else {
            p.move(to: v(96, 98))
            p.addCurve(to: v(58, 48), control1: v(82, 96), control2: v(49, 76))
            p.addCurve(to: v(76, 48), control1: v(66, 23), control2: v(81, 27))
            p.addCurve(to: v(5, 5), control1: v(66, 81), control2: v(21, 67))
            p.move(to: v(2, 27)); p.addQuadCurve(to: v(5, 5), control: v(4, 16))
            p.addQuadCurve(to: v(20, 13), control: v(12, 10))
        }
        return p
    }
}

private struct Annotation: View {
    var text: String
    var left: Bool
    var end: CGPoint
    var width: CGFloat
    var height: CGFloat
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let scale = min(width / 635, 1.12)
        let length = (left ? 85 : 91) * scale
        let h = left ? height * 0.434 : 50 * scale
        let ink = left && scheme == .light ? Color(rgb: 0x173246) : Color(rgb: 0xFFFCED)
        let x = left ? end.x - length - 5 : end.x + length + 8
        ZStack {
            InkArrow(left: left).stroke(ink, style: StrokeStyle(lineWidth: max(2.1, 2.6 * scale), lineCap: .round, lineJoin: .round))
                .background {
                    if scheme == .light {
                        InkArrow(left: left).stroke(left ? .white.opacity(0.83) : Color(rgb: 0x143042, alpha: 0.75), style: StrokeStyle(lineWidth: 4.6 * scale, lineCap: .round, lineJoin: .round))
                    }
                }
                .frame(width: length, height: h)
                .position(x: (end.x + x) * 0.5, y: end.y + (left ? -1 : 1) * h * 0.5)
            Text(text).font(.custom("BradleyHandITCTT-Bold", fixedSize: 19.5 * scale))
                .foregroundStyle(ink).fixedSize().rotationEffect(.degrees(left ? -9 : -6))
                .shadow(color: left && scheme == .light ? .white : .clear, radius: 1.6)
                .position(x: min(width - 72 * scale, max(68 * scale, x + (left ? 6 : 8) * scale)),
                          y: end.y + (left ? -1 : 1) * (h + 16 * scale))
        }.shadow(color: .black.opacity(left && scheme == .light ? 0 : 0.65), radius: 1.7, y: 1)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct ExampleSwitch: View {
    var on: Bool
    @Environment(\.colorScheme) var scheme
    var body: some View {
        Capsule().fill(on ? Color(rgb: 0x1284FC) : Color(rgb: scheme == .dark ? 0x717276 : 0xC5C6CA))
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(.white).shadow(color: .black.opacity(0.17), radius: 1, y: 1).padding(2)
            }.frame(width: 39, height: 23)
    }
}

struct SettingPicture: View {
    @Environment(\.colorScheme) var scheme
    let model: PermissionExample
    let setting: ExampleSetting
    private var ink: Ink { Ink(scheme) }
    private var folder: Bool { setting == .folder }
    private var canAdd: Bool { [.disk, .accessibility].contains(setting) }
    private var plus: Bool { model.showMissing && canAdd }
    private var panelTitle: String {
        switch setting {
        case .accessibility: "Accessibility"
        case .login: "Allow in the Background"
        default: "Full Disk Access"
        }
    }
    private var picker: Bool { model.picker }

    var body: some View {
        Color.clear.aspectRatio(2.86, contentMode: .fit).overlay {
            GeometryReader { geo in
                let width = geo.size.width, height = geo.size.height
                let boxWidth = min(379, max(folder ? 318 : 290, width * 0.51))
                let boxHeight: CGFloat = min(163, max(135, height * 0.69))
                let x = width * (plus ? 0.545 : 0.468), y = height * 0.494
                let left = x - boxWidth * 0.5
                let right = x + boxWidth * 0.5
                ZStack(alignment: .topLeading) {
                    Landscape()
                    LinearGradient(stops: [.init(color: .clear, location: 0.58), .init(color: .black.opacity(ink.dark ? 0.32 : 0.46), location: 1)], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                    settingsPanel(width: boxWidth, height: boxHeight)
                        .position(x: x, y: y)
                    if !picker {
                        if plus {
                            Annotation(text: "Add it here", left: true, end: CGPoint(x: left + 18, y: y + boxHeight/2 - 17), width: width, height: height)
                        } else if !model.enabledInExample {
                            Annotation(text: folder ? "Just Notes" : "Turn this on", left: false,
                                       end: CGPoint(x: right - (folder ? 49 : 32), y: y + 14), width: width, height: height)
                        }
                    }
                    Text(model.enabledInExample ? "Example only. Your Mac’s settings haven’t changed." : "Interactive example")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.87), radius: 2, y: 1)
                        .padding(.leading, 15).padding(.bottom, 12)
                        .frame(width: width, height: height, alignment: .bottomLeading)
                        .allowsHitTesting(false)
                }.frame(width: width, height: height)
            }
        }.clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(ink.face.opacity(0.10), lineWidth: 0.8).allowsHitTesting(false) }
            .accessibilityElement(children: .contain).accessibilityLabel("System Settings example, \(panelTitle)")
    }

    private func settingsPanel(width: CGFloat, height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)
        let surface = Color(rgb: ink.dark ? 0x303237 : 0xF1F2F5)
        let row = Color(rgb: ink.dark ? 0x414348 : 0xFFFFFF)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if picker {
                    Image(systemName: "folder.fill").foregroundStyle(.blue)
                } else {
                    HStack(spacing: 13) {
                        Image(systemName: "chevron.left")
                        Image(systemName: "chevron.right").opacity(0.32)
                    }.font(.system(size: 13, weight: .semibold)).padding(.horizontal, 11).frame(height: 28)
                        .background(ink.dark ? Color.white.opacity(0.09) : .white, in: Capsule())
                        .overlay { Capsule().strokeBorder(ink.rule, lineWidth: 0.5) }
                        .accessibilityHidden(true)
                }
                Text(picker ? "Applications" : panelTitle).font(SetupType.rowTitle).lineLimit(1).minimumScaleFactor(0.9)
                Spacer(minLength: 0)
            }.padding(.horizontal, 15).frame(height: (height - 54) * 0.55)
            if picker {
                Button { model.pickExampleApp() } label: {
                    HStack(spacing: 10) {
                        Mark(side: 36)
                        Text("Notes CLI.app").font(SetupType.label)
                        Spacer()
                        Image(systemName: "arrow.turn.down.left").foregroundStyle(ink.body)
                    }.padding(.horizontal, 13).frame(height: 54).background(row, in: RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(Press(tone: .plain)).padding(.horizontal, 12).accessibilityLabel("Choose Notes CLI in Applications")
            } else if plus {
                HStack(spacing: 9) {
                    Image(systemName: "app.dashed").font(.system(size: 23, weight: .light))
                    Text("No apps added").font(SetupType.body)
                }.foregroundStyle(ink.quiet).frame(maxWidth: .infinity).frame(height: 54)
                    .background(row, in: RoundedRectangle(cornerRadius: 11)).padding(.horizontal, 12)
            } else {
                HStack(spacing: 9) {
                    Mark(side: 39).shadow(color: .black.opacity(0.16), radius: 2, y: 1.5)
                    Text("Notes CLI").font(SetupType.rowTitle).lineLimit(1).fixedSize()
                    Spacer(minLength: 1)
                    Button { model.toggleExample() } label: {
                        if folder {
                            Text(model.enabledInExample ? "Notes only" : "Choose Folders")
                                .font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                                .padding(.horizontal, 10).frame(height: 24).background(ink.faint, in: Capsule())
                        } else {
                            ExampleSwitch(on: model.enabledInExample)
                        }
                    }.buttonStyle(.plain)
                        .accessibilityLabel(folder ? "Choose Folders in example" : "Notes CLI switch in example")
                        .accessibilityValue(model.enabledInExample ? "On" : "Off")
                        .help("Try this in the illustration. Your Mac’s settings stay the same.")
                }.padding(.leading, 10).padding(.trailing, 18).frame(height: 57)
                    .background {
                        RoundedRectangle(cornerRadius: 13, style: .continuous).fill(row)
                            .shadow(color: .black.opacity(ink.dark ? 0.20 : 0.08), radius: 4, y: 2)
                    }
                    .overlay { RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.white.opacity(ink.dark ? 0.10 : 0.7), lineWidth: 0.7) }
                    .padding(.horizontal, 10)
            }
            HStack(spacing: 1) {
                if picker {
                    Spacer()
                    Text("Select the app above").font(.system(size: 12)).foregroundStyle(ink.body).padding(.trailing, 17)
                } else if canAdd {
                    Button { model.addExampleApp() } label: {
                        Image(systemName: "plus").frame(width: 32, height: 25)
                            .background(plus ? ink.gold : .clear, in: Capsule()).foregroundStyle(plus ? Color.black : ink.face)
                    }.buttonStyle(.plain).accessibilityLabel("Add Notes CLI in the example")
                    Rectangle().fill(ink.rule).frame(width: 1, height: 13)
                    Image(systemName: "minus").opacity(0.32).frame(width: 32).accessibilityHidden(true)
                    Spacer()
                } else {
                    Text(folder ? "\(model.enabledInExample ? "group.com.apple.notes" : "Select the Apple Notes folder")" : "Login Items & Extensions")
                        .font(.system(size: 12)).foregroundStyle(ink.body)
                    Spacer()
                }
            }.font(.system(size: 14, weight: .medium)).padding(.leading, canAdd ? 16 : 21).frame(maxHeight: .infinity)
        }.frame(width: width, height: height)
            .background {
                shape.fill(surface).shadow(color: .black.opacity(0.38), radius: 13, y: 8)
                    .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
            }
            .overlay { shape.strokeBorder(.white.opacity(ink.dark ? 0.18 : 0.8), lineWidth: 1) }
    }
}
