import SwiftUI

struct HelpPane: View {
    let model: SetupModel
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Heading("Help")
            if model.operations.preview {
                Detail("This preview uses fictional notes. It leaves System Settings, your apps and your notes alone. Close the window to reset it.").padding(.top, 10)
            }
            Subhead("Finish setup later").padding(.top, 24)
            Detail("Close this window, then open Notes CLI from Applications to resume. If macOS asks you to quit and reopen, follow the prompt.").padding(.top, 7)
            Subhead("Notes CLI isn’t responding").padding(.top, 22)
            Detail("In System Settings, open General, then Login Items & Extensions. Allow Notes CLI to run in the background. If you just updated, save your work, log out of your Mac and back in.").padding(.top, 7)
            if model.flow == .installer {
                Subhead("Search and privacy").padding(.top, 22)
                Detail("Use Command-F to search. Sample notes stay separate from Apple Notes. When you connect an app, it can read your notes and may send them to its provider. You can change its access or disconnect it in Connected apps.").padding(.top, 7)
                HStack {
                    Action("Notes Access", "lock") { model.navigate(.access) }
                    Action("Connected Apps", "square.grid.2x2") { model.navigate(.apps) }
                }.padding(.top, 14)
                if model.canRemove {
                    Line().padding(.vertical, 22)
                    Subhead("Remove Notes CLI")
                    Detail("Review which connections, settings and background services setup will remove for your Mac account. Your Apple Notes stay in place.").padding(.top, 7)
                    Action("Uninstall Notes CLI…", "trash", .mild, small: true, run: model.reviewRemoval).padding(.top, 13)
                }
            } else { Action("Close Window", run: close).padding(.top, 20) }
        }
    }
}

struct RemovalPane: View {
    let model: SetupModel
    let close: () -> Void
    private var removed: Bool { model.page == .removed }
    private var shared: Bool { model.removals.contains { $0.status == "kept_shared" } }
    private var remaining: [SetupRemoval] { model.removals.filter(\.connectionMayRemain) }
    private var title: String {
        if model.removalNeedsReview { return "Uninstall couldn’t finish" }
        if !removed { return "Uninstall for this user?" }
        if !remaining.isEmpty { return "Check remaining connections" }
        return model.operations.preview ? "Preview complete" : "Removal complete"
    }
    private func status(_ item: SetupRemoval) -> String {
        switch item.status {
        case "would_remove": "Remove"
        case "would_keep_modified", "kept_modified": "Custom settings kept"
        case "would_keep_custom_profile", "kept_custom_profile": "Custom profile kept"
        case "would_keep_unverified", "kept_unverified": "Couldn’t verify ownership"
        case "kept foreign route": "Other connection kept"
        case "already_absent": "Already disconnected"
        case "kept_shared": "Shared app stays"
        case "removed": "Removed"
        default: "Check settings"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Heading(title)
            if model.removalNeedsReview {
                Detail("Some items may already be gone. Your Apple Notes stay in place. Review the list again before retrying.")
                HStack {
                    Action("Review Again", "arrow.clockwise", .main, run: model.reviewRemoval)
                    Action("Cancel", run: model.back)
                }
            } else { review }
        }
    }
    private var review: some View {
        Group {
            if model.operations.preview {
                Detail("This is a preview. Your Mac and your notes stay as they are.")
            } else if removed {
                Detail("Your Apple Notes are still in place. Reopen apps you disconnected to end their access.")
            } else {
                Detail("This stops Notes CLI and removes the items marked Remove for your Mac account. Your Apple Notes stay in place.")
            }
            Line()
            if model.removals.isEmpty { Detail("No managed items to remove.") }
            ForEach(Array(model.removals.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(item.item).font(SetupType.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(status(item)).font(SetupType.label).fixedSize()
                }
            }
            Line()
            if !remaining.isEmpty {
                Detail("These connections may still work: \(remaining.map(\.item).formatted(.list(type: .and))). To stop access, remove Notes CLI in each app’s settings and reopen the app.")
                if remaining.contains(where: { $0.status.hasSuffix("custom_profile") }) {
                    Detail("Check both the default and custom Claude Code profiles. Setup left them alone.")
                }
            }
            if shared {
                Detail("The shared app stays in Applications. If no one else uses it, you can move it to the Trash after uninstalling.")
            }
            Detail("If you installed the command with Homebrew, run brew uninstall notescli to remove it.")
            HStack {
                if removed {
                    Action("Done", nil, .main, run: close)
                    if shared { Action("Show in Finder", "folder", run: model.showSharedApp) }
                } else {
                    Action("Cancel", run: model.back)
                    if model.removals.contains(where: { $0.status == "would_remove" }) {
                        Action("Uninstall…", nil, .remove, run: model.confirmRemoval)
                    }
                }
            }
        }
    }
}
