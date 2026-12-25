import NotesMCP
import SwiftUI

struct NeedsPermission: View {
    let model: SetupModel
    var body: some View {
        HStack(spacing: 8) {
            if model.accessIssue != .unverifiedApp {
                Detail("Connect Apple Notes before changing this setting.")
                Spacer(minLength: 0)
                Action("Notes Access", "lock", .mild, small: true) { model.navigate(.access) }
            } else {
                Detail("Replace the unverified copy of Notes CLI before changing settings.")
            }
        }
    }
}

struct AppsPane: View {
    let model: SetupModel
    let compact: Bool
    @Environment(\.colorScheme) var scheme
    var ink: Ink { Ink(scheme) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Heading("Connected apps")
                Spacer()
                if model.canScanApps {
                    Action("Scan Again", "arrow.clockwise", .mild, small: true) { model.scan() }
                }
            }
            Detail(compact ? "New apps can only read notes at first. They may share notes with their providers." : "Choose which apps can read your notes. New connections start with read-only access. Apps may send note content to their providers.")
                .padding(.top, compact ? 5 : 10).padding(.bottom, compact ? 7 : 17)
            if !model.notesVerified { NeedsPermission(model: model).padding(.bottom, 12) }
            ForEach(model.apps) { app in
                if case .connected(let readOnly, let mode) = app.connection {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(ink.green).frame(width: 17)
                        Text(app.client.label).font(SetupType.label)
                        Text("\(mode.rawValue.capitalized), \(readOnly ? "read only" : "can edit")").font(SetupType.caption).foregroundStyle(ink.body)
                        Spacer(minLength: 0)
                        if model.selection.isEmpty && model.canScanApps {
                            if model.notesVerified {
                                Action("Change", nil, .mild, small: true) { model.select(app) }
                                    .accessibilityLabel("Change access for \(app.client.label)")
                            }
                            Button { model.confirmDisconnect(app) } label: {
                                Image(systemName: "minus.circle").font(.system(size: 16)).foregroundStyle(ink.body).frame(width: 30, height: 30)
                            }.buttonStyle(Press(tone: .plain)).accessibilityLabel("Disconnect \(app.client.label)").help("Disconnect \(app.client.label)…")
                        } else if model.selection.contains(app.id) {
                            Text("Changing access").foregroundStyle(ink.accent).font(SetupType.caption)
                        }
                    }.frame(height: 46)
                } else {
                    newConnection(app)
                }
                Line()
            }
            if !model.selection.isEmpty { options.padding(.top, compact ? 10 : 16) }
            else if model.notesVerified {
                let connected = model.apps.contains(where: \.canDisconnect)
                let available = model.apps.contains { $0.connection == .available }
                Detail(connected ? "Use the minus button to disconnect an app." : available ? "Select one or more apps to review their access." : "Open a supported app on this Mac, then scan again. Notes CLI leaves custom settings alone.").padding(.top, 20)
            }
        }
    }
    private func newConnection(_ app: SetupApp) -> some View {
        let checked = model.selection.contains(app.id)
        let status = checked ? "Selected" : app.connection == .available ? "No access" : app.connection.label
        return Button { model.select(app) } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 4.5).fill(checked ? ink.gold : ink.faint)
                    .frame(width: 17, height: 17)
                    .overlay {
                        if checked { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.black) }
                        else { RoundedRectangle(cornerRadius: 4.5).strokeBorder(ink.quiet.opacity(0.65), lineWidth: 0.8) }
                    }
                Text(app.client.label).font(SetupType.label)
                Spacer()
                Text(status).foregroundStyle(checked ? ink.accent : ink.body).font(SetupType.caption)
            }.frame(height: 46).padding(.horizontal, 9).contentShape(Rectangle())
        }.buttonStyle(Press(tone: .plain)).padding(.horizontal, -9).disabled(!model.notesVerified || !app.connection.selectable || model.revisingConnection)
            .accessibilityLabel(app.client.label).accessibilityValue(status)
            .accessibilityAddTraits(checked ? .isSelected : [])
    }
    var options: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("Tools").font(SetupType.label)
                HStack(spacing: 2) {
                    ForEach(MCPToolMode.allCases, id: \.self) { mode in
                        Button { model.choices.mode = mode } label: {
                            Text(mode.rawValue.capitalized).font(.system(size: 13, weight: .medium)).padding(.horizontal, 13)
                                .frame(height: 26).background(model.choices.mode == mode ? ink.desk : .clear, in: Capsule())
                        }.buttonStyle(.plain).accessibilityAddTraits(model.choices.mode == mode ? .isSelected : [])
                    }
                }.padding(3).background(ink.faint, in: Capsule())
            }
            Detail(model.choices.explanation).padding(.top, 6)
            HStack(spacing: 8) {
                if !model.readOnly {
                    Toggle(isOn: Binding(get: { !model.choices.readOnly }, set: { model.choices.readOnly = !$0 })) {
                        Text(model.revisingConnection ? "Allow \(model.selectedNames) to change notes" : "Allow selected apps to change notes").font(SetupType.label)
                    }.toggleStyle(.switch).tint(ink.accent)
                }
                if compact { Spacer(minLength: 4); review }
            }.padding(.top, compact ? 8 : 13)
            Text(model.choices.readOnly || model.readOnly ? "Read only. \(model.selectedNames) can’t change your notes." : "\(model.selectedNames) can \(model.choices.accessDescription).")
                .font(SetupType.body).foregroundStyle(model.choices.readOnly ? ink.body : ink.face)
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(.top, 7)
            if !compact { review.padding(.top, 16) }
        }
    }
    private var review: some View {
        HStack(spacing: 8) {
            Action("Review Access…", nil, .main, run: model.confirmConnections)
            Action("Cancel", nil, .quiet) { model.selection = [] }
        }
    }
}

private extension SetupChoices {
    var explanation: String {
        switch mode {
        case .essential: "Search, browse and read notes and attachments."
        case .standard: "Adds checklists, backlinks, tables and note counts."
        case .advanced: "Includes all tools, such as exports and Notes settings."
        }
    }
}

struct EditorPane: View {
    let model: SetupModel
    @Environment(\.colorScheme) var scheme
    var ink: Ink { Ink(scheme) }
    let formats = [("Checklist", "checklist"), ("Heading", "textformat.size.larger"), ("Block Quote", "text.quote")]
    private var statusTitle: String {
        switch model.editorStatus {
        case .enabled: model.operations.preview ? "Editor on in preview" : "Editor is on"
        case .stopped, .needsAccessibility: "The editor isn’t running"
        default: "Start now and at login"
        }
    }
    private var statusDescription: String {
        switch model.editorStatus {
        case .enabled: "Turning the editor off keeps your notes and editor settings."
        case .needsAccessibility: "The editor starts at login, but macOS blocked Accessibility. Start it again to review access or turn it off."
        case .stopped: "The editor is set to start at login. Start it again or turn it off to remove it from login items."
        default: "The editor is optional. It needs Accessibility permission, which lets Notes CLI control your Mac."
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
                Heading("Notes editor")
                Detail("Add a formatting toolbar to Apple Notes. Type / to insert a checklist, a heading or a quote. Try a format in the sample below.")
                    .padding(.top, 10).padding(.bottom, 24)
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Weekend hike").font(.system(size: 19, weight: .semibold))
                        Spacer()
                        Text("Sample note").foregroundStyle(ink.quiet).font(.system(size: 13))
                    }
                    Text("Meet at the north trailhead at 6:30.")
                    Group {
                        switch model.demoFormat {
                        case 0: Label("Pack the camera", systemImage: "circle").labelStyle(.titleAndIcon)
                        case 1: Text("Pack the camera").font(SetupType.section)
                        case 2: HStack { Capsule().fill(ink.gold).frame(width: 3, height: 20); Text("Pack the camera").foregroundStyle(ink.body) }
                        default: HStack(spacing: 3) { Text("/").foregroundStyle(ink.accent); Rectangle().fill(ink.accent).frame(width: 2, height: 17); Text("Pack the camera").foregroundStyle(ink.body) }
                        }
                    }.frame(height: 23)
                    Line()
                    HStack(spacing: 5) {
                        ForEach(formats.indices, id: \.self) { index in
                            Action(formats[index].0, formats[index].1, model.demoFormat == index ? .main : .mild, small: true) { model.demoFormat = model.demoFormat == index ? nil : index }
                        }
                    }
                }.padding(23).background(ink.faint, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                Subhead(statusTitle).padding(.top, 28)
                Detail(statusDescription)
                    .padding(.top, 8).padding(.bottom, 19)
                if model.readOnly { Detail("Editor setup is unavailable in read-only mode.") }
                else if model.canDisableEditor {
                    HStack(spacing: 8) {
                        if model.canSetUpEditor { Action("Start Editor", nil, .main) { model.setUpEditor(enable: true) } }
                        Action("Turn Off Editor…", run: model.confirmDisableEditor)
                    }
                    if !model.notesVerified && !model.editorEnabled { NeedsPermission(model: model).padding(.top, 12) }
                }
                else if !model.notesVerified { NeedsPermission(model: model) }
                else if model.canSetUpEditor {
                    HStack(spacing: 8) {
                        Action("Enable Editor", nil, .main) { model.setUpEditor(enable: true) }
                        Action("Leave Off", nil, .quiet) { model.setUpEditor(enable: false) }
                    }
                } else { Detail("Couldn’t check the editor. Reopen Notes CLI from Applications.") }
        }
    }
}
