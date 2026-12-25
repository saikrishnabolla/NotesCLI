import NotesHost
import SwiftUI

struct InstallationWarning: View {
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Heading("Check your installation")
            Detail("Notes CLI couldn’t verify this copy of the app. Leave its permissions unchanged.")
            Line()
            Subhead("Replace Notes CLI")
            Detail("Close setup. Download a fresh copy, drag it to Applications and open it from there.")
            Action("Close Window", run: close)
        }
    }
}

struct AccessSummary: View {
    let model: SetupModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Heading(model.operations.preview ? "Connected in preview" : "Apple Notes is connected")
            Detail(model.operations.preview ? "This preview uses only the sample notes. Your Mac’s permissions haven’t changed." : "You can search your notes here or in Terminal. You choose which other apps can read or change notes.")
            HStack(spacing: 10) {
                Action("Search Notes", "magnifyingglass", .main) { model.navigate(.search) }
                Action("Check Again", "arrow.clockwise", run: model.checkAccess)
            }
            Line()
            Subhead("Change access")
            Detail("To stop access, disconnect apps in Connected apps and reopen them. In System Settings > Privacy & Security, turn off Notes CLI under Full Disk Access. Under Automation, turn off its access to Notes too. Automation alone can still let apps read and change notes.")
            HStack {
                Action("Open Full Disk Access", "arrow.up.right", run: model.openSettings)
                Spacer()
                Action("Done", nil, .quiet, run: close)
            }
        }
    }
}

struct PermissionPane: View {
    let model: SetupModel
    let setting: ExampleSetting
    let close: () -> Void
    private var example: PermissionExample { model.example }
    private var editor: Bool { setting == .accessibility }
    private var folder: Bool { setting == .folder }
    private var login: Bool { setting == .login }
    private var missing: Bool { !folder && !login && example.showMissing }
    private var title: String {
        switch setting {
        case .login: model.accessIssue == .unavailable ? "Notes CLI isn’t responding" : "Allow background access"
        case .accessibility: "Allow Accessibility for the editor"
        case .folder: "Connect the Notes folder"
        case .disk: "Connect Apple Notes"
        }
    }
    private var explanation: String {
        switch setting {
        case .accessibility: "Accessibility lets Notes CLI control your Mac. The editor uses it for slash commands and formatting in Apple Notes."
        case .login: "In System Settings, open General, then Login Items & Extensions. Allow Notes CLI to run in the background so it can check access."
        case .folder: "You can limit access to the Apple Notes folder. In Full Disk Access, click +, add Notes CLI from Applications and click Choose Folders."
        case .disk: "Notes CLI needs Full Disk Access to read Apple Notes on this Mac.\nThis permission also lets it read other protected files."
        }
    }
    private var hint: String {
        if missing {
            let folder = model.permissionApp == CapabilityHostPaths.personalApp ? "~/Applications" : "Applications"
            return "Click + below the list in System Settings. Choose Notes CLI in \(folder), then turn it on."
        }
        if login { return "Turn on Notes CLI, then come back and choose Try Again." }
        if folder { return "Press Shift-Command-G, paste this path and select only this folder." }
        if editor {
            return model.flow == .accessibility ? "Turn on Notes CLI, then close this window and try the editor again." : "Turn on Notes CLI, then choose Try Again to start the editor now and at login."
        }
        return "Turn on Notes CLI in System Settings. We’ll check access when you return."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Heading(title)
            Detail(explanation, SetupType.reading).padding(.top, 10).frame(maxWidth: 615, alignment: .leading)
            SettingPicture(model: example, setting: setting).padding(.top, 21)
            Text(hint).font(SetupType.body).fixedSize(horizontal: false, vertical: true).lineSpacing(3).padding(.top, 20)
            if folder {
                HStack {
                    Text(PermissionGuide.notesFolder).font(.system(size: 13, design: .monospaced))
                        .lineLimit(1).minimumScaleFactor(0.78).textSelection(.enabled)
                    Spacer()
                    Action(model.copied == PermissionGuide.notesFolder ? "Copied" : "Copy Path", "doc.on.doc", .mild, small: true) {
                        model.copy(PermissionGuide.notesFolder)
                    }
                }.padding(.top, 8)
            }
            HStack(spacing: 10) {
                if login {
                    Action("Open Login Items", "arrow.up.right", .main, run: model.openLoginItems)
                    Action("Try Again", "arrow.clockwise") {
                        if model.page == .install { model.prepare() } else { model.checkAccess() }
                    }
                    if model.canRepair { Action("Repair Setup", nil, .quiet, run: model.repair) }
                } else if editor {
                    Action("Open Accessibility", "arrow.up.right", .main, run: model.openSettings)
                    if model.flow == .accessibility {
                        Action("Done", nil, .quiet, run: close)
                    } else {
                        Action("Try Again", "arrow.clockwise") { model.setUpEditor(enable: true) }
                        Spacer(minLength: 0)
                        Action(model.editorStatus.hasLoginItem ? "Back" : "Skip Editor", nil, .quiet) { model.setUpEditor(enable: false) }
                    }
                } else {
                    Action("Open Full Disk Access", "arrow.up.right", .main, run: model.openSettings)
                    Action("Check Again", "arrow.clockwise", run: model.checkAccess)
                }
            }.padding(.top, 18)
            Line().padding(.top, 22).padding(.bottom, 8)
            if !folder && !login {
                ExpandLabel(title: "Can’t find Notes CLI in the list?", open: missing, run: example.toggleMissing)
                if missing { missingApp.padding(.leading, 19).padding(.bottom, 4) }
            }
            ExpandLabel(title: login ? "Did you just update Notes CLI?" : "What if macOS asks me to quit?", open: example.helpOpen) {
                if missing { example.toggleMissing() }
                example.helpOpen.toggle()
            }
            if example.helpOpen {
                Detail(login ? "An older copy may still be running. Save your work, log out of your Mac and back in, then reopen Notes CLI." : "Choose Quit & Reopen. If setup doesn’t return, open Notes CLI from Applications to pick up where you left off.")
                    .padding(.leading, 26).padding(.top, 3)
            }
        }
    }

    private var missingApp: some View {
        HStack(spacing: 8) {
            if let target = model.permissionApp {
                Mark(side: 34).onDrag {
                    guard model.permissionApp == target, model.verifiedPermissionTarget() else { return NSItemProvider() }
                    return NSItemProvider(object: target as NSURL)
                }.help("Drag Notes CLI into System Settings")
                Detail("You can also drag this icon into the list.")
            } else {
                Mark(side: 34)
                Detail("Try the + button in the example above.")
            }
            Spacer(minLength: 0)
            Action("Show in Finder", "folder", .mild, small: true, run: model.showSharedApp)
        }
    }
}
