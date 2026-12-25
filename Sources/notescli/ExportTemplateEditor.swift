import AppKit
import NotesCore
import NotesSync

@MainActor
final class ExportTemplateEditor: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextViewDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 510),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    let editor = NSTextView()
    let preview = NSTextView()
    private let status = NSTextField(labelWithString: "")
    private let mode = NSSegmentedControl(labels: ["Preview", "Markdown"], trackingMode: .selectOne, target: nil, action: nil)
    private var source: ExportTemplateSource

    static func run(source: ExportTemplateSource?) throws {
        let app = NSApplication.shared
        guard !NSScreen.screens.isEmpty, app.activationPolicy() == .regular || app.setActivationPolicy(.regular) else {
            throw NotesError("editor_unavailable", "The template editor needs a macOS desktop session.")
        }
        let controller = ExportTemplateEditor(source: source)
        app.delegate = controller
        app.mainMenu = controller.menu()
        withExtendedLifetime(controller) { app.run() }
        app.delegate = nil
    }

    init(source: ExportTemplateSource? = nil) {
        self.source = source ?? ExportTemplateSource(text: ExportTemplateExample.details.text)
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 850, height: 430)
        window.contentView = layout()
        window.initialFirstResponder = editor
        editor.delegate = self
        load(self.source)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        confirmChanges() ? .terminateNow : .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmChanges() }
    func windowWillClose(_ notification: Notification) { NSApp.stop(nil) }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        func submenu(_ name: String) -> NSMenu {
            let menu = NSMenu(title: name)
            bar.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        submenu("Notes CLI").addItem(withTitle: "Quit Notes CLI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("File")
        file.addItem(withTitle: "Open…", action: #selector(openFile), keyEquivalent: "o").target = self
        file.addItem(withTitle: "Save", action: #selector(saveFile), keyEquivalent: "s").target = self
        let saveAsItem = file.addItem(withTitle: "Save As…", action: #selector(saveAs), keyEquivalent: "s")
        saveAsItem.target = self
        saveAsItem.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return bar
    }

    private func layout() -> NSView {
        let examples = NSPopUpButton(frame: .zero, pullsDown: true)
        examples.addItem(withTitle: "Examples")
        for example in ExportTemplateExample.allCases {
            let item = NSMenuItem(title: example.rawValue, action: #selector(applyExample(_:)), keyEquivalent: "")
            item.target = self
            examples.menu?.addItem(item)
        }
        mode.selectedSegment = 0
        mode.target = self
        mode.action = #selector(updatePreview)
        mode.setAccessibilityLabel("Sample note display")

        let fields = NSStackView(views: ExportTemplate.Field.allCases.map(fieldButton) + [NSView()])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.distribution = .fill
        fields.edgeInsets = NSEdgeInsets(top: 10, left: 18, bottom: 10, right: 12)
        fields.spacing = 5
        let sidebar = stack([header("Insert field"), divider(), fields], vertical: true)
        let input = stack([header("Markdown template", control: examples), divider(), scroll(editor, editable: true)], vertical: true)
        let output = stack([header("Sample note", control: mode), divider(), scroll(preview, editable: false)], vertical: true)
        let columns = stack([sidebar, divider(vertical: true), input, divider(vertical: true), output])
        sidebar.widthAnchor.constraint(equalToConstant: 160).isActive = true
        input.widthAnchor.constraint(equalTo: output.widthAnchor, multiplier: 0.9).isActive = true

        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        status.isSelectable = true
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let open = NSButton(title: "Open…", target: self, action: #selector(openFile))
        let saveAsButton = NSButton(title: "Save As…", target: self, action: #selector(saveAs))
        let save = NSButton(title: "Save", target: self, action: #selector(saveFile))
        save.bezelColor = .controlAccentColor
        let footer = NSStackView(views: [status, NSView(), open, saveAsButton, save])
        footer.edgeInsets = NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18)
        footer.heightAnchor.constraint(equalToConstant: 54).isActive = true
        return stack([columns, divider(), footer], vertical: true)
    }

    private func stack(_ views: [NSView], vertical: Bool = false) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = vertical ? .vertical : .horizontal
        stack.alignment = vertical ? .leading : .top
        stack.distribution = .fill
        stack.spacing = 0
        for view in views {
            let dimension = vertical ? view.widthAnchor : view.heightAnchor
            dimension.constraint(equalTo: vertical ? stack.widthAnchor : stack.heightAnchor).isActive = true
        }
        return stack
    }

    private func divider(vertical: Bool = false) -> NSBox {
        let line = NSBox(frame: NSRect(x: 0, y: 0, width: vertical ? 1 : 10, height: vertical ? 10 : 1))
        line.boxType = .separator
        (vertical ? line.widthAnchor : line.heightAnchor).constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func header(_ title: String, control: NSView? = nil) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        let row = NSStackView(views: [label, NSView()])
        if let control { row.addArrangedSubview(control) }
        row.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 14)
        row.heightAnchor.constraint(equalToConstant: 48).isActive = true
        return row
    }

    private func fieldButton(_ field: ExportTemplate.Field) -> NSButton {
        let label: String, symbol: String
        switch field {
        case .title: (label, symbol) = ("Title", "textformat")
        case .body: (label, symbol) = ("Body", "text.alignleft")
        case .folder: (label, symbol) = ("Folder", "folder")
        case .tags: (label, symbol) = ("Tags", "tag")
        case .created: (label, symbol) = ("Created", "calendar")
        case .modified: (label, symbol) = ("Modified", "clock")
        case .id: (label, symbol) = ("Note ID", "number")
        case .account: (label, symbol) = ("Account ID", "person.crop.circle")
        }
        let button = NSButton(title: label, target: self, action: #selector(insertField(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(field.rawValue)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.alignment = .left
        button.isBordered = false
        button.contentTintColor = .linkColor
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        button.toolTip = "Insert \(field.placeholder)"
        button.setAccessibilityLabel("Insert \(label)")
        return button
    }

    private func scroll(_ text: NSTextView, editable: Bool) -> NSScrollView {
        text.isRichText = !editable
        text.isEditable = editable
        text.allowsUndo = editable
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticTextCompletionEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.smartInsertDeleteEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 14, height: 18)
        text.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5
        text.defaultParagraphStyle = style
        text.setAccessibilityLabel(editable ? "Markdown template" : "Sample note")
        let scroll = NSScrollView()
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    @objc private func insertField(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, let field = ExportTemplate.Field(rawValue: name) else { return }
        replace(editor.selectedRange(), with: field.placeholder)
    }

    @objc private func applyExample(_ sender: NSMenuItem) {
        guard let example = ExportTemplateExample(rawValue: sender.title) else { return }
        replace(NSRange(location: 0, length: editor.string.utf16.count), with: example.text)
    }

    private func replace(_ range: NSRange, with text: String) {
        window.makeFirstResponder(editor)
        editor.breakUndoCoalescing()
        editor.insertText(text, replacementRange: range)
        editor.breakUndoCoalescing()
        editor.scrollRangeToVisible(editor.selectedRange())
    }

    func textDidChange(_ notification: Notification) { updatePreview() }

    @objc private func updatePreview() {
        let text = editor.string
        window.isDocumentEdited = text != source.text
        let range = NSRange(location: 0, length: text.utf16.count)
        let layout = editor.layoutManager
        layout?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        if !text.contains(ExportTemplate.Field.body.placeholder) {
            status.stringValue = "Without {{body}}, exported files omit the note text."
        } else if let url = source.url {
            status.stringValue = "notescli export --template '\(url.path.replacingOccurrences(of: "'", with: "'\\''"))'"
        } else {
            status.stringValue = "Save the template, then run notescli export --template PATH."
        }
        // Bound live parsing and repeated {{body}} expansion independently of the export file limit.
        guard text.utf8.count <= 64 * 1024 else {
            preview.string = "Preview is available for templates up to 64 KB."
            return
        }
        for field in ExportTemplate.Field.allCases {
            var start = text.startIndex
            while let match = text.range(of: field.placeholder, range: start..<text.endIndex) {
                layout?.addTemporaryAttribute(.foregroundColor, value: NSColor.linkColor, forCharacterRange: NSRange(match, in: text))
                start = match.upperBound
            }
        }
        let markdown = ExportTemplatePreview.markdown(text)
        if mode.selectedSegment == 1 {
            preview.textStorage?.setAttributedString(NSAttributedString(string: markdown, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular), .foregroundColor: NSColor.labelColor,
            ]))
        } else if markdown.utf8.count <= 256 * 1024 {
            preview.textStorage?.setAttributedString(ExportTemplatePreview.formatted(markdown))
        } else {
            preview.string = "The preview is over 256 KB. Select Markdown to see the full text."
        }
    }

    private func load(_ template: ExportTemplateSource) {
        source = template
        window.title = template.url?.lastPathComponent ?? "Markdown Export Template"
        window.representedURL = template.url
        editor.string = template.text
        editor.undoManager?.removeAllActions()
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        updatePreview()
    }

    @objc private func openFile() {
        let panel = NSOpenPanel()
        panel.title = "Open Template"
        guard panel.runModal() == .OK, let url = panel.url, confirmChanges() else { return }
        do { load(try ExportTemplateSource.read(url)) }
        catch { show(error) }
    }

    @objc private func saveFile() { _ = save(to: source.url) }
    @objc private func saveAs() { _ = save(to: nil) }

    private func save(to existing: URL?) -> Bool {
        var url = existing
        if url == nil {
            let panel = NSSavePanel()
            panel.title = "Save Template"
            panel.nameFieldStringValue = source.url?.lastPathComponent ?? "note-template.md"
            guard panel.runModal() == .OK else { return false }
            url = panel.url
        }
        guard let url else { return false }
        do {
            if existing != nil, try ExportTemplateSource.read(url).text != source.text {
                throw NotesError("template_changed", "The template changed on disk. Use Save As to keep your edits in a separate file.")
            }
            source = try ExportTemplateSource.save(editor.string, to: url)
            window.title = url.lastPathComponent
            window.representedURL = url
            updatePreview()
            return true
        } catch { show(error); return false }
    }

    private func confirmChanges() -> Bool {
        guard window.isDocumentEdited else { return true }
        let alert = NSAlert()
        alert.messageText = "Save changes to this template?"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save(to: source.url)
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    private func show(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = (error as? NotesError)?.message ?? error.localizedDescription
        alert.runModal()
    }
}
