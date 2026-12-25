import AppKit
import NotesCore
import NotesSync

enum ExportTemplateExample: String, CaseIterable {
    case details = "Note details"
    case simple = "Title and body"
    case linked = "Link to Apple Notes"
    case archive = "Archive record"

    var text: String {
        switch self {
        case .details:
            return """
            # {{title}}

            **Folder:** {{folder}}

            **Tags:** {{tags}}

            {{body}}

            *Last edited: {{modified}}*

            """
        case .simple:
            return "# {{title}}\n\n{{body}}\n"
        case .linked:
            return "# [{{title}}](applenotes://showNote?identifier={{id}})\n\n{{body}}\n"
        case .archive:
            return """
            # {{title}}

            - Note ID: `{{id}}`
            - Account ID: `{{account}}`
            - Folder: {{folder}}
            - Created: {{created}}
            - Modified: {{modified}}
            - Tags: {{tags}}

            {{body}}

            """
        }
    }
}

enum ExportTemplatePreview {
    static let summary = NoteSummary(
        id: NoteID(uuid: "4AFD425B-0AD2-42F7-A2D0-4156519C180B"), title: "Point Reyes day hike",
        snippet: "", folderID: nil, folderPath: ["Trips", "California"], accountID: "sample-account",
        created: ISO8601DateFormatter().date(from: "2026-05-13T10:00:00Z"),
        modified: ISO8601DateFormatter().date(from: "2026-05-16T17:30:00Z"),
        isPinned: false, isLocked: false, isDeleted: false, hasChecklist: true,
        attachmentCount: 0, tags: ["hiking", "coast"]
    )

    static func markdown(_ template: String) -> String {
        ExportTemplate.render(template, summary: summary, body: """
        Meet at the Bear Valley trailhead at **8:30 am**. Follow the creek to the coast and stop for lunch at the overlook.

        ## Before we leave

        - [x] Download the trail map
        - [ ] Check the tide times
        - [ ] Pack lunch and binoculars
        """)
    }

    /// Build text from parsed runs only. Never import HTML, open links or resolve attachments.
    @MainActor
    static func formatted(_ markdown: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for paragraph in NotesMarkdownDocument(parsing: markdown).paragraphs {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = 12
            style.firstLineHeadIndent = CGFloat(min(8, paragraph.indent)) * 16
            if paragraph.quoteDepth > 0 { style.firstLineHeadIndent += 14 }
            style.headIndent = style.firstLineHeadIndent
            var size: CGFloat = 15
            var prefix = ""
            var runs = paragraph.runs
            switch paragraph.kind {
            case .title: size = 26
            case .heading: size = 20
            case .subheading: size = 17
            case .bulleted: prefix = "•  "
            case .numbered: prefix = "\(paragraph.startNumber ?? 1).  "
            case .checklist: prefix = paragraph.checked == true ? "☑  " : "☐  "
            case .table: runs = [NotesMarkdownRun(text: paragraph.plainText, code: true)]
            case .divider: runs = [NotesMarkdownRun(text: "────────────")]
            case .monospaced: style.paragraphSpacing = 0
            case .body: break
            }
            if !prefix.isEmpty {
                style.headIndent += 20
                style.paragraphSpacing = 6
                runs.insert(NotesMarkdownRun(text: prefix), at: 0)
            }
            for run in runs + [NotesMarkdownRun(text: "\n")] {
                var font = run.code ? NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
                    : NSFont.systemFont(ofSize: size, weight: size > 15 || run.bold ? .semibold : .regular)
                if run.italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: font, .paragraphStyle: style,
                    .foregroundColor: paragraph.quoteDepth > 0 ? NSColor.secondaryLabelColor : NSColor.labelColor,
                ]
                if run.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if run.strikethrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if run.link != nil { attributes[.foregroundColor] = NSColor.linkColor }
                let text = run.resource.map { $0.alt.isEmpty ? "[Attachment]" : $0.alt } ?? run.text
                result.append(NSAttributedString(string: text, attributes: attributes))
            }
        }
        return result
    }
}
