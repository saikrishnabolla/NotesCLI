import NotesCore
import SwiftUI

struct SetupView: View {
    static let size = CGSize(width: 960, height: 684)
    static let minimum = CGSize(width: 810, height: 560)
    @Bindable var model: SetupModel
    let close: () -> Void
    @Environment(\.colorScheme) private var systemScheme
    private var scheme: ColorScheme { model.dark.map { $0 ? .dark : .light } ?? systemScheme }
    private var ink: Ink { Ink(scheme) }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 875
            HStack(spacing: 0) {
                if model.sidebarVisible {
                    SetupSidebar(model: model, close: close)
                        .frame(width: compact ? 202 : 224)
                }
                VStack(spacing: 0) {
                    pathBar
                    ScrollView {
                        pane(compactHeight: geometry.size.height < 645)
                            .frame(maxWidth: 706, alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .top)
                            .padding(.horizontal, compact ? 26 : 38)
                            .padding(.top, geometry.size.height < 600 ? 8 : 18)
                            .padding(.bottom, 26)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(model.page == .sample ? model.sample.title : model.page.rawValue)
                    if let busy = model.busy {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(busy).font(SetupType.body)
                            Spacer()
                        }.padding(.vertical, 14).padding(.horizontal, 26)
                    } else if let message = model.notice {
                        Line()
                        Hint(text: message).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 13).padding(.horizontal, 26)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(ink.desk)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(ink.rule.opacity(0.72), lineWidth: 0.8).allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(ink.dark ? 0.12 : 0.045), radius: 2, y: 1)
                .padding([.vertical, .trailing], 8)
                .padding(.leading, model.sidebarVisible ? 0 : 8)
            }
        }
        .background(ink.sidebar).foregroundStyle(ink.face).tint(ink.accent)
        .font(SetupType.body).ignoresSafeArea()
        .environment(\.setupIcon, model.icon).environment(\.colorScheme, scheme)
        .onChange(of: model.dark) { _, value in
            NSApp.appearance = value.flatMap { NSAppearance(named: $0 ? .darkAqua : .aqua) }
        }
        .disabled(model.busy != nil)
        .alert(isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            model.alert ?? Alert(title: Text("Notes CLI"))
        }
    }

    private var pathBar: some View {
        let title = model.sidebarVisible ? "Hide Sidebar" : "Show Sidebar"
        let note = model.page == .sample
        let group = note ? "Sample notes" : [.access, .install, .editor, .apps, .terminal].contains(model.page) ? "Settings" : "Notes CLI"
        return HStack(spacing: 13) {
            Button { model.sidebarVisible.toggle() } label: {
                Image(systemName: "sidebar.left").font(.system(size: 15)).frame(width: 32, height: 32)
            }.buttonStyle(Press(tone: .plain)).accessibilityLabel(title).help(title + " (⌃⌘S)")
            Rectangle().fill(ink.rule).frame(width: 1, height: 17)
            Text(group).foregroundStyle(ink.quiet)
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(ink.quiet)
            Text(note ? model.sample.title : model.page.label).fontWeight(.medium)
            Spacer(minLength: 0)
            if model.operations.preview && !model.sidebarVisible { Text("Preview").foregroundStyle(ink.quiet) }
        }.font(.system(size: 12.5)).lineLimit(1).padding(.leading, model.sidebarVisible ? 17 : 86)
            .padding(.trailing, 24).frame(height: 55)
    }

    @ViewBuilder private func pane(compactHeight: Bool) -> some View {
        switch model.page {
        case .install, .access:
            if model.accessIssue == .unverifiedApp { InstallationWarning(close: close) }
            else if model.showLoginItems { PermissionPane(model: model, setting: .login, close: close) }
            else if model.page == .install { SearchPane(model: model, firstLaunch: true, compact: compactHeight, close: close) }
            else if model.notesVerified { AccessSummary(model: model, close: close) }
            else { PermissionPane(model: model, setting: model.folderOnly ? .folder : .disk, close: close) }
        case .editor:
            if model.accessIssue == .unverifiedApp { InstallationWarning(close: close) }
            else if model.needsAccessibility && (model.canSetUpEditor || model.flow == .accessibility) {
                PermissionPane(model: model, setting: .accessibility, close: close)
            } else { EditorPane(model: model) }
        case .apps: AppsPane(model: model, compact: compactHeight)
        case .finish, .search: SearchPane(model: model, compact: compactHeight, close: close)
        case .sample: NotePane(model: model, note: model.sample)
        case .terminal: TerminalPane(model: model, compact: compactHeight)
        case .help: HelpPane(model: model, close: close)
        case .uninstall, .removed: RemovalPane(model: model, close: close)
        }
    }
}

private struct SetupSidebar: View {
    let model: SetupModel
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    private var ink: Ink { Ink(scheme) }
    private var installer: Bool { model.flow == .installer }
    private var status: String {
        if model.operations.preview { return "Setup preview" }
        if model.readOnly { return "Read only" }
        return "On this Mac"
    }

    var body: some View {
        GeometryReader { geometry in
            let tight = geometry.size.height < 601
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Mark(side: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Notes CLI").font(.system(size: 13, weight: .semibold))
                        Text(status).font(SetupType.caption).foregroundStyle(ink.body)
                    }
                }.padding(.leading, 6).padding(.top, tight ? 37 : 42).padding(.bottom, tight ? 12 : 23)
                if model.page != .removed {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            if installer || (model.notesVerified && model.flow != .accessibility) {
                                label("Workspace")
                                row(.search, "magnifyingglass")
                            }
                            Button { model.settingsExpanded.toggle() } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: "slider.horizontal.3").frame(width: 17)
                                    Text("Settings").fontWeight(.medium)
                                    Spacer()
                                    chevron(model.settingsExpanded)
                                }.padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
                            }.buttonStyle(Press(tone: .plain)).accessibilityValue(model.settingsExpanded ? "Expanded" : "Collapsed")
                            if model.settingsExpanded {
                                VStack(alignment: .leading, spacing: 1) {
                                    if installer || model.steps.contains(.access) { row(.access, nil, enabled: model.notesVerified) }
                                    if installer { row(.apps, nil) }
                                    if installer || model.steps.contains(.editor) { row(.editor, nil, enabled: model.editorEnabled) }
                                    if installer { row(.terminal, nil) }
                                }.padding(.leading, 9).overlay(alignment: .leading) { ink.rule.frame(width: 1).padding(.vertical, 2) }
                                    .padding(.leading, 18)
                            }
                            if installer {
                                Button { model.samplesExpanded.toggle() } label: {
                                    HStack {
                                        Text("Sample notes").font(SetupType.sidebarGroup)
                                        Spacer()
                                        chevron(model.samplesExpanded)
                                    }.foregroundStyle(ink.quiet).padding(.horizontal, 10).frame(height: 27).contentShape(Rectangle())
                                }.buttonStyle(Press(tone: .plain)).padding(.top, tight ? 11 : 23)
                                    .accessibilityValue(model.samplesExpanded ? "Expanded" : "Collapsed")
                                if model.samplesExpanded {
                                    ForEach(ExampleNote.examples) { note in
                                        row(.sample, ["mountain.2", "fork.knife", "map"][note.id], note: note)
                                    }
                                }
                            }
                        }.font(SetupType.body).padding(.bottom, 6)
                    }.scrollBounceBehavior(.basedOnSize)
                }
                Spacer(minLength: 2)
                HStack(spacing: 2) {
                    if model.page != .removed { row(.help, "questionmark.circle") }
                    Spacer(minLength: 0)
                    let toggle = ink.dark ? "Use light appearance" : "Use dark appearance"
                    Button { model.dark = !ink.dark } label: {
                        Image(systemName: ink.dark ? "sun.max" : "moon").frame(width: 31, height: 32)
                    }.buttonStyle(Press(tone: .plain)).accessibilityLabel(toggle).help(toggle + " (⌘L)")
                    Menu {
                        Button("Use System Appearance") { model.dark = nil }.disabled(model.dark == nil)
                        if installer && model.page != .removed {
                            Divider()
                            Button("Uninstall Notes CLI…", action: model.reviewRemoval).disabled(!model.canRemove)
                        }
                        Divider()
                        Button("Close Window", action: close)
                    } label: {
                        Image(systemName: "ellipsis").foregroundStyle(ink.face).frame(width: 31, height: 32)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 31, height: 32)
                        .accessibilityLabel("More options").help("More options")
                }.font(.system(size: 15)).padding(.trailing, 4).padding(.bottom, 14)
            }.padding(.horizontal, 12).frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(SetupType.sidebarGroup).foregroundStyle(ink.quiet)
            .padding(.horizontal, 10).frame(height: 27)
    }

    private func chevron(_ open: Bool) -> some View {
        Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold))
            .frame(width: 13).accessibilityHidden(true)
    }

    private func row(_ page: SetupModel.Page, _ symbol: String?, note: ExampleNote? = nil, enabled: Bool = false) -> some View {
        let current = model.page == .install ? SetupModel.Page.access : model.page == .finish ? .search : model.page
        let selected = current == page && (note == nil || note?.id == model.sample.id)
        let title = note?.title ?? page.label
        return Button {
            if let note { model.openSample(note) }
            else if page == .search && installer { model.focusSearch() }
            else { model.navigate(page) }
        } label: {
            HStack(spacing: 9) {
                if let symbol { Image(systemName: symbol).font(.system(size: 14)).frame(width: 17) }
                Text(title).font(selected ? SetupType.label : SetupType.body).lineLimit(1).minimumScaleFactor(0.92)
                Spacer(minLength: 0)
                if page == .search && installer {
                    Text("⌘F").font(.system(size: 12)).foregroundStyle(ink.quiet).accessibilityHidden(true)
                } else if enabled {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(ink.green)
                }
            }.padding(.horizontal, 10).frame(height: symbol == nil ? 32 : 34)
                .background(selected ? ink.selected : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }.buttonStyle(Press(tone: .navigation)).accessibilityLabel(title).accessibilityValue(enabled ? "Enabled" : "")
            .accessibilityAddTraits(selected ? .isSelected : []).disabled(!model.canNavigate)
    }
}
