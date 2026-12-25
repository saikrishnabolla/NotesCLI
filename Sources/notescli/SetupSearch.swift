import Foundation
import NotesCore
import NotesHost
import SwiftUI

// No request on launch, on keystrokes, or while using the sample library.
// The regular picker remains available for sorting, folders and larger result sets.
enum SetupSearch {
    static let limit = 20

    static func arguments(for text: String) throws -> [String] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = ["--read-only", "--json", "--backend", "default", "--limit", String(limit)]
        if query.isEmpty { return ["list"] + options }
        guard EditorSearchQuery(query) != nil, !query.utf8.contains(0) else {
            throw NotesError("invalid_search", "Shorten your search and try again.")
        }
        // Treat text that looks like a command flag as literal search input.
        return ["search"] + options + ["--", query]
    }

    static func run(_ arguments: [String], preview: Bool,
                    verify: () -> Bool = SetupOperations.verifyInstallation,
                    job: () -> pid_t? = { HostAppService.installedProcess() },
                    probe: (pid_t) -> Bool? = { CapabilityHostClient.notesAccessReady(expectedPeer: $0) },
                    capture: ([String], pid_t) throws -> Data = capture) throws -> Data {
        guard !preview else { throw NotesError("preview_only", "This preview uses only sample notes.") }
        var peer: pid_t?
        let granted = try SetupOperations.installedAccess(verify: verify) {
            guard let pid = job() else { return nil }
            peer = pid
            return probe(pid)
        }
        guard granted, let peer else { throw NotesError("host_not_ready", "Check Notes access again to search your notes.") }
        return try capture(arguments, peer)
    }

    private static func capture(_ arguments: [String], _ peer: pid_t) throws -> Data {
        let output = try? CapabilityHostClient.capture(arguments: arguments, replyTimeoutSeconds: 30, expectedPeer: peer)
        guard let output, output.exitCode == 0 else { throw failure(stderr: output?.stderr) }
        return output.stdout
    }

    static func failure(stderr: Data?) -> NotesError {
        if let stderr, let error = try? JSONDecoder().decode(NotesError.self, from: stderr), error.code == "automation_denied" {
            return NotesError("automation_denied", "To open a result, allow Notes CLI to control Notes in System Settings > Privacy & Security > Automation. You can still search here.")
        }
        // Don't show raw command output, which may include note contents.
        return NotesError("search_failed", "Notes CLI couldn’t complete the request. Check Notes access and try again.")
    }
}

struct LiveSearchPane: View {
    @Bindable var model: SetupModel
    let close: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme
    private var ink: Ink { Ink(scheme) }
    private var recent: Bool { model.liveQuery.allSatisfy(\.isWhitespace) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Heading("Search Apple Notes")
                Spacer()
                Label("Connected", systemImage: "checkmark.circle.fill").font(SetupType.caption).foregroundStyle(ink.green)
            }
            Detail("Search for a title or a phrase. Select a result to open it in Apple Notes.").padding(.top, 10)
            HStack(spacing: 10) {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(ink.quiet)
                    TextField("Search Apple Notes", text: $model.liveQuery).font(SetupType.reading).textFieldStyle(.plain).focused($focused)
                        .onSubmit { model.searchNotes() }
                        .onExitCommand { model.liveQuery = ""; focused = false }
                    if !model.liveQuery.isEmpty {
                        Button { model.liveQuery = ""; focused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(ink.quiet)
                        }.accessibilityLabel("Clear search").buttonStyle(.plain)
                    }
                }.padding(.horizontal, 14).frame(height: 42).background(ink.faint, in: RoundedRectangle(cornerRadius: 11))
                    .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(focused ? ink.accent : ink.rule, lineWidth: focused ? 1.4 : 0.7) }
                Action(recent ? "Show Recent" : "Search", nil, .main, run: model.searchNotes)
            }.padding(.vertical, 22)
            if let notes = model.liveResults {
                Subhead(recent ? "Recent notes" : "Search results")
                if notes.isEmpty { Detail(recent ? "No recent notes." : "No matching notes. Try another word.").padding(.vertical, 16) }
                ForEach(notes, id: \.id) { note in
                    Button { model.openNote(note) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: note.isLocked ? "lock" : note.hasChecklist ? "checklist" : "note.text").foregroundStyle(ink.body)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(note.title.isEmpty ? "Untitled" : note.title).font(SetupType.rowTitle).lineLimit(1)
                                if !note.isLocked && !note.snippet.isEmpty { Text(note.snippet).font(SetupType.body).foregroundStyle(ink.body).lineLimit(1) }
                                Text(note.folderPath.joined(separator: " › ")).font(SetupType.caption).foregroundStyle(ink.quiet).lineLimit(1)
                            }
                            Spacer(minLength: 3)
                            Image(systemName: "arrow.up.right").foregroundStyle(ink.quiet).font(.system(size: 13))
                        }.padding(12).contentShape(Rectangle())
                    }.buttonStyle(Press(tone: .plain)).help("Open in Apple Notes")
                    Line()
                }
                if notes.count == SetupSearch.limit { Detail("Showing the first \(SetupSearch.limit). For more results, open the note picker.").padding(.top, 12) }
            } else {
                Line()
                Subhead("Browse by folder").padding(.top, 22)
                Detail("The note picker lets you filter by folder, sort notes and copy links.").padding(.top, 7)
            }
            HStack(spacing: 10) {
                Action("Open Note Picker", "rectangle.and.text.magnifyingglass", run: model.openSearch)
                Spacer()
                Action("Done", nil, .quiet, run: close)
            }.padding(.top, 16)
        }.onAppear { focused = true }.onChange(of: model.searchFocus) { focused = true }
    }
}
