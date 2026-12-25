import AppKit
import NotesCore
import SwiftUI

@MainActor
final class SetupWindow: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model: SetupModel
    private let window: NSWindow

    static func prepareApplication(_ application: NSApplication) throws {
        // Finder can launch us as a regular app. AppKit returns false if the policy is unchanged.
        guard !application.isRunning, !NSScreen.screens.isEmpty,
              application.activationPolicy() == .regular || application.setActivationPolicy(.regular) else {
            throw NotesError("setup_unavailable", "Setup needs a local Mac desktop session.")
        }
    }

    static func run(preview: Bool, readOnly: Bool, flow: SetupFlow = .installer, terminalLock: Int32? = nil) throws -> Bool {
        let lock = !preview && terminalLock == nil ? try FinderSetup.acquire(readOnly: readOnly) : nil
        if !preview && terminalLock == nil && lock == nil { return false }
        defer { if let lock { close(lock) } }
        let application = NSApplication.shared
        try prepareApplication(application)
        let env = ProcessInfo.processInfo.environment
        let step = env["NOTESCLI_SETUP_PREVIEW_STEP"].flatMap(SetupModel.Page.init)
        let model = SetupModel(preview: preview, readOnly: readOnly, previewPage: step, flow: flow,
                               previewFolderOnly: env["NOTESCLI_SETUP_PREVIEW_FOLDER"] != "0")
        let setup = SetupWindow(model: model)
        if !preview {
            DistributedNotificationCenter.default().addObserver(setup, selector: #selector(bringForward(_:)), name: FinderSetup.reopen, object: nil)
        }
        defer { if !preview { DistributedNotificationCenter.default().removeObserver(setup) } }
        application.delegate = setup
        withExtendedLifetime(setup) { application.run() }
        application.delegate = nil
        return setup.model.notesVerified
    }

    init(model: SetupModel) {
        self.model = model
        window = NSWindow(contentRect: NSRect(origin: .zero, size: SetupView.size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.title = model.operations.preview ? "Notes CLI Setup (Preview)" : "Notes CLI Setup"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.delegate = self
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.minSize = SetupView.minimum
        // Closing always targets setup, even while System Settings has focus.
        let view = NSHostingView(rootView: SetupView(model: model) { [weak window] in window?.performClose(nil) })
        view.sizingOptions = []
        window.contentView = view
        window.setFrame(NSRect(origin: .zero, size: SetupView.size), display: false)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        func group(_ title: String) -> NSMenu {
            let submenu = NSMenu(title: title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
            return submenu
        }
        let appMenu = group("Notes CLI")
        appMenu.addItem(withTitle: "Hide Notes CLI", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        for (title, key) in [("Close", "w"), ("Quit Notes CLI Setup", "q")] {
            appMenu.addItem(withTitle: title, action: #selector(NSWindow.performClose(_:)), keyEquivalent: key).target = window
        }
        let edit = group("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        if model.flow == .installer {
            edit.addItem(.separator())
            edit.addItem(withTitle: "Search Notes", action: #selector(find), keyEquivalent: "f").target = self
        }
        let view = group("View")
        let sidebar = view.addItem(withTitle: "Toggle Sidebar", action: #selector(toggleSidebar), keyEquivalent: "s")
        sidebar.target = self
        sidebar.keyEquivalentModifierMask = [.command, .control]
        view.addItem(withTitle: "Switch Appearance", action: #selector(toggleAppearance), keyEquivalent: "l").target = self
        view.addItem(withTitle: "Use System Appearance", action: #selector(systemAppearance), keyEquivalent: "").target = self
        NSApp.mainMenu = menu
        if let icon = model.icon { NSApp.applicationIconImage = icon }
        window.center()
        bringForward()
        model.resumeIfNeeded()
        if model.flow == .accessibility { model.openSettings() }
    }

    @objc private func find() { model.focusSearch() }
    @objc private func toggleSidebar() { model.sidebarVisible.toggle() }
    @objc private func toggleAppearance() { model.dark = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua }
    @objc private func systemAppearance() { model.dark = nil }

    @objc private func bringForward(_ notification: Notification? = nil) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        bringForward()
        return false
    }

    func applicationDidResignActive(_ notification: Notification) {
        if !model.operations.preview { model.leftForSettings() }
    }
    func applicationDidBecomeActive(_ notification: Notification) { model.returnedFromSettings() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { model.busy == nil && sender.attachedSheet == nil }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        windowShouldClose(window) ? .terminateNow : .terminateCancel
    }
    func windowWillClose(_ notification: Notification) { NSApp.stop(nil) }
}
