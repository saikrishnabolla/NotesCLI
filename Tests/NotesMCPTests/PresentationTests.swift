import XCTest
import NotesCore
import NotesMCP

final class PresentationTests: XCTestCase {
    func testRelativeDateUsesLiteralHumanLabels() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_800_014_400)
        XCTAssertEqual(NotePresentation.relativeDate(now.addingTimeInterval(-90), now: now, calendar: calendar), "1m ago")
        XCTAssertEqual(NotePresentation.relativeDate(now.addingTimeInterval(-7_200), now: now, calendar: calendar), "2h ago")
        XCTAssertEqual(NotePresentation.relativeDate(now.addingTimeInterval(-86_400), now: now, calendar: calendar), "yesterday 12:00")
    }
    func testHighlightRendersWithoutSplittingSharedBoldFormatting() throws {
        var note = try InMemoryNotes.sample().note("welcome")
        note.document = NoteDocument(text: "notescli-test-smoke", runs: [
            AttributeRun(length: 4, paragraph: ParagraphStyle(kind: .body), font: FontStyle(bold: true), highlight: .purple),
            AttributeRun(length: 15, paragraph: ParagraphStyle(kind: .body), font: FontStyle(bold: true)),
        ])

        XCTAssertEqual(
            try NotePresentation.render(note, format: "markdown", attachments: false),
            "**<mark data-apple-notes-highlight=\"purple\">note</mark>scli-test-smoke**"
        )
        XCTAssertEqual(
            try NotePresentation.render(note, format: "html", attachments: false),
            "<div><strong><mark data-apple-notes-highlight=\"purple\" style=\"background-color:#BA55D333\">note</mark>scli-test-smoke</strong></div>"
        )
    }

    func testMarkdownPrefixesEveryListItemCoveredByOneRun() throws {
        var note = try InMemoryNotes.sample().note("welcome")
        note.document = NoteDocument(text: "one\ntwo\nthree\n", runs: [
            AttributeRun(length: 8, paragraph: ParagraphStyle(kind: .bulleted)),
            AttributeRun(length: 6, paragraph: ParagraphStyle(kind: .body)),
        ])

        XCTAssertEqual(try NotePresentation.render(note, format: "markdown", attachments: false), "- one\n- two\nthree\n")
    }

    func testFormatsAndAttachments() throws {
        var note = try InMemoryNotes.sample().note("welcome")
        note.document = NoteDocument(text: "Bold\nTask\n\u{fffc}", runs: [
            AttributeRun(length: 5, paragraph: ParagraphStyle(kind: .heading), font: FontStyle(bold: true)),
            AttributeRun(length: 5, paragraph: ParagraphStyle(kind: .checklist, checked: true)),
            AttributeRun(length: 1, attachment: InlineRef(id: "a", typeUTI: "public.text"))])
        note.attachments = [Attachment(id: "a", typeUTI: "public.text", filename: "example.txt", filePath: "/tmp/example.txt")]
        let markdown = try NotePresentation.render(note, format: "markdown")
        XCTAssertTrue(markdown.contains("## **Bold")); XCTAssertTrue(markdown.contains("example.txt"))
        XCTAssertTrue(markdown.contains("- [x] Task"))
        let text = try NotePresentation.render(note, format: "text", attachments: false)
        XCTAssertEqual(text, "Bold\nTask\n")
        let html = try NotePresentation.render(note, format: "html")
        XCTAssertTrue(html.contains("<strong>")); XCTAssertTrue(html.contains("href="))
        let json = try NotePresentation.render(note, format: "json", attachments: false)
        let decoded = try JSONDecoder().decode(JSONNote.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.attachments.isEmpty)
        XCTAssertEqual(decoded.document?.runs.map(\.length), [5, 5, 1])
        XCTAssertNil(decoded.document?.runs.last?.attachment)
        let filtered = NotePresentation.JSONNote(note, attachments: false, includeRevision: true)
        let value = try XCTUnwrap(NotePresentation.object(filtered) as? [String: Any])
        XCTAssertEqual(value["revision"] as? String, NoteRevision.value(note))
        XCTAssertFalse(String(decoding: try NotePresentation.json(filtered), as: UTF8.self).contains("example.txt"))
        XCTAssertEqual(note.document?.runs.last?.attachment?.id, "a")
        XCTAssertFalse(json.contains("\"revision\""))
        let stored = try NotePresentation.json(note)
        XCTAssertNil(try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [String: Any])["revision"])
        XCTAssertEqual(try NotePresentation.render(note, format: "json"), String(decoding: stored, as: UTF8.self))
    }
    private struct JSONNote: Decodable {
        let document: NoteDocument?
        let attachments: [Attachment]
    }
    func testLockedNotesAndHTMLEscaping() throws {
        var note = try InMemoryNotes.sample().note("welcome")
        note.document = nil
        XCTAssertEqual(try NotePresentation.render(note, format: "text"), "[Locked note]")
        note.document = NoteDocument(text: "<script>&\"", runs: [])
        XCTAssertEqual(try NotePresentation.render(note, format: "html"), "<div>&lt;script&gt;&amp;&quot;</div>")
    }
}
