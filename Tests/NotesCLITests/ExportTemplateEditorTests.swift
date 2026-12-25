import AppKit
import NotesCore
import NotesSync
import XCTest
@testable import notescli

final class ExportTemplateEditorTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testEditorDoesNotNeedOutputOrAnAccessibleNotesBackend() throws {
        let command = try XCTUnwrap(NotesCLI.parseAsRoot(["export", "--edit-template"]) as? Export)
        XCTAssertTrue(command.editTemplate)
        XCTAssertThrowsError(try Export.parse(["--edit-template", "--prune"]))
        XCTAssertThrowsError(try Export.parse(["--edit-template", "--format", "html"]))
        XCTAssertThrowsError(try Export.parse(["--edit-template", "--out", "other"]))
        XCTAssertThrowsError(try Export.parse(["--combine"]))
        XCTAssertThrowsError(try Export.parse(["--embed-media"]))

        let invalid = try temporaryDirectory().appendingPathComponent("invalid.md")
        try Data([0xff]).write(to: invalid)
        let editor = try Export.parse(["--backend", "unavailable", "--edit-template", "--template", invalid.path])
        XCTAssertThrowsError(try editor.run()) { error in
            XCTAssertEqual((error as? NotesError)?.code, "invalid_encoding")
        }
    }

    func testSavedTemplateWorksWithTheExportCommand() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("旅行 notes.md")
        let template = "# {{title}}\n\n{{folder}}: {{tags}}\n{{body}}\n{{id}} {{unknown}}\n"
        _ = try ExportTemplateSource.save(template, to: file)
        XCTAssertEqual(try Data(contentsOf: file), Data(template.utf8))
        XCTAssertEqual(try ExportTemplateSource.resolve(file.path).text, template)
        XCTAssertEqual(try ExportTemplateSource.resolve(template).text, template)
        XCTAssertThrowsError(try ExportTemplateSource.read(URL(fileURLWithPath: "/etc/hosts")))

        let output = root.appendingPathComponent("out")
        let command = try Export.parse(["--backend", "fake", "--template", file.path, "--out", output.path, "--filename", "{{id}}"])
        try command.run()
        let exported = try String(contentsOf: output.appendingPathComponent("Notes/welcome.md"), encoding: .utf8)
        XCTAssertEqual(exported, "# Welcome\n\nNotes: demo\nWelcome to notescli. Browse your shopping notes. #demo\nwelcome {{unknown}}\n")
    }

    func testAllFieldsAndExamplesUseExportSubstitutions() {
        let fields = "{{title}}|{{body}}|{{id}}|{{account}}|{{folder}}|{{tags}}|{{created}}|{{modified}}|{{title}}|{{other}}"
        let rendered = ExportTemplate.render(fields, summary: ExportTemplatePreview.summary, body: "sample")
        XCTAssertEqual(rendered, "Point Reyes day hike|sample|4AFD425B-0AD2-42F7-A2D0-4156519C180B|sample-account|Trips/California|hiking, coast|2026-05-13T10:00:00Z|2026-05-16T17:30:00Z|Point Reyes day hike|{{other}}")
        for example in ExportTemplateExample.allCases {
            let preview = ExportTemplatePreview.markdown(example.text)
            XCTAssertFalse(preview.contains("{{"))
            XCTAssertTrue(preview.contains(ExportTemplatePreview.summary.title))
            XCTAssertTrue(preview.contains("Download the trail map"))
        }
    }

    @MainActor
    func testPreviewNeverCreatesLinksOrAttachments() async {
        let sample = """
        ![Lighthouse](https://example.invalid/image.png) [Map](file:///tmp/map.pdf)

        <script>fetch('https://example.invalid/')</script>
        """
        let text = ExportTemplatePreview.formatted(sample)
        XCTAssertTrue(text.string.contains("Lighthouse"))
        XCTAssertTrue(text.string.contains("Map"))
        XCTAssertTrue(text.string.contains("<script>"))
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, _, _ in
            XCTAssertNil(attributes[.link])
            XCTAssertNil(attributes[.attachment])
        }
    }

    @MainActor
    func testFieldInsertionExamplesAndLivePreview() async throws {
        _ = NSApplication.shared
        let file = try temporaryDirectory().appendingPathComponent("My template.md")
        let original = try ExportTemplateSource.save("🌲 old note", to: file)
        let controller = ExportTemplateEditor(source: try ExportTemplateSource.read(file))
        let root = try XCTUnwrap(controller.window.contentView)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
        let controls = descendants(root)
        let buttons = controls.compactMap { $0 as? NSButton }
        for field in ExportTemplate.Field.allCases {
            XCTAssertTrue(buttons.contains { $0.identifier?.rawValue == field.rawValue })
        }
        let title = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "title" })
        controller.editor.setSelectedRange((controller.editor.string as NSString).range(of: "old"))
        title.performClick(nil)
        XCTAssertEqual(controller.editor.string, "🌲 {{title}} note")
        XCTAssertEqual(controller.preview.string, "🌲 Point Reyes day hike note\n")
        XCTAssertTrue(controller.window.isDocumentEdited)
        controller.editor.undoManager?.undo()
        XCTAssertEqual(controller.editor.string, "🌲 old note")
        XCTAssertFalse(controller.window.isDocumentEdited)

        let examples = try XCTUnwrap(controls.compactMap { $0 as? NSPopUpButton }.first?.menu)
        let index = examples.indexOfItem(withTitle: ExportTemplateExample.simple.rawValue)
        XCTAssertGreaterThan(index, 0)
        examples.performActionForItem(at: index)
        XCTAssertEqual(controller.editor.string, ExportTemplateExample.simple.text)
        XCTAssertTrue(controller.preview.string.hasPrefix("Point Reyes day hike\n"))
        let mode = try XCTUnwrap(controls.compactMap { $0 as? NSSegmentedControl }.first)
        mode.selectedSegment = 1
        mode.sendAction(mode.action, to: mode.target)
        XCTAssertEqual(controller.preview.string, ExportTemplatePreview.markdown(controller.editor.string))
        XCTAssertEqual(try ExportTemplateSource.read(file).text, original.text)
        let save = try XCTUnwrap(buttons.first { $0.title == "Save" })
        save.performClick(nil)
        XCTAssertFalse(controller.window.isDocumentEdited)
        XCTAssertEqual(try ExportTemplateSource.read(file).text, ExportTemplateExample.simple.text)
    }

    /// Set NOTESCLI_TEMPLATE_SCREENSHOT to a PNG path to capture just the offscreen editor.
    @MainActor
    func testEditorSnapshot() async throws {
        _ = NSApplication.shared
        let controller = ExportTemplateEditor()
        controller.window.appearance = NSAppearance(named: .aqua)
        let view = try XCTUnwrap(controller.window.contentView)
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(controller.window.isVisible)
        XCTAssertGreaterThan(controller.editor.frame.width, 300)
        XCTAssertGreaterThan(controller.preview.frame.width, 350)
        XCTAssertGreaterThan(try XCTUnwrap(controller.preview.enclosingScrollView).frame.height, 375)
        XCTAssertTrue(controller.preview.string.contains(ExportTemplatePreview.summary.title))
        guard let path = ProcessInfo.processInfo.environment["NOTESCLI_TEMPLATE_SCREENSHOT"] else { return }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // NSWindow normally paints the background behind its transparent content view.
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap)).cgContext
        context.setBlendMode(.destinationOver)
        controller.window.effectiveAppearance.performAsCurrentDrawingAppearance {
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            context.fill(view.bounds)
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
