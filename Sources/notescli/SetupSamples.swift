import NotesCore
import NotesHost
import SwiftUI

struct SearchPane: View {
    @Bindable var model: SetupModel
    var firstLaunch = false
    var compact = false
    let close: () -> Void
    @Environment(\.colorScheme) var scheme
    @FocusState private var focused: Bool
    var ink: Ink { Ink(scheme) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.useLiveSearch {
                LiveSearchPane(model: model, close: close)
            } else {
                samples
            }
        }
    }

    private var samples: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Heading(firstLaunch ? "Connect Apple Notes" : "Search notes")
                Spacer()
                if model.notesVerified {
                    Label("Connected in preview", systemImage: "checkmark.circle.fill").font(SetupType.caption).foregroundStyle(ink.green)
                }
            }
            if firstLaunch {
                Detail(model.existingApp ? "Notes CLI runs in the background and starts when you log in. You choose whether to allow access to Notes in System Settings." : "Setup installs Notes CLI in Applications and starts it at login. You choose whether to allow access to Notes in System Settings.").padding(.top, compact ? 5 : 10)
                HStack(spacing: 8) {
                    Action(model.existingApp ? "Start Notes CLI" : "Install Notes CLI", nil, .main, run: model.prepare)
                    Action("Later", nil, .quiet) { model.navigate(.search) }
                }.padding(.top, compact ? 10 : 19)
                Line().padding(.top, compact ? 11 : 23)
            } else {
                Detail("Try a title, a folder or a word from a sample note.").padding(.top, 10)
            }
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(ink.quiet)
                TextField("Search sample notes", text: $model.query).font(SetupType.reading).textFieldStyle(.plain)
                    .focused($focused).onSubmit { if let first = model.results.first { model.openSample(first) } }
                    .onExitCommand { if model.query.isEmpty { focused = false } else { model.query = "" } }
                if !model.query.isEmpty {
                    Button { model.query = ""; focused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(ink.quiet)
                    }.accessibilityLabel("Clear search").buttonStyle(.plain)
                }
            }.padding(.horizontal, 15).frame(height: 46).background(ink.faint, in: RoundedRectangle(cornerRadius: 13))
                .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(focused ? ink.accent : ink.rule, lineWidth: focused ? 1.4 : 0.7) }
                .padding(.vertical, compact ? 10 : 20)
                .onAppear { if !firstLaunch { focused = true } }
                .onChange(of: model.searchFocus) { focused = true }
            HStack {
                Subhead(model.query.isEmpty ? "Sample notes" : "Search results")
                Spacer()
                Text("\(model.results.count) of \(ExampleNote.examples.count)").font(SetupType.caption).foregroundStyle(ink.quiet)
            }.padding(.bottom, 7)
            ForEach(model.results) { note in
                Button { model.openSample(note) } label: {
                    HStack(spacing: 19) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(note.title).font(SetupType.rowTitle)
                            Text(note.intro).lineLimit(1).foregroundStyle(ink.body).font(SetupType.body)
                            HStack(spacing: 6) {
                                Image(systemName: "folder").foregroundStyle(ink.accent)
                                Text(note.folder)
                                Text(note.date).padding(.leading, 7)
                            }.foregroundStyle(ink.quiet).font(.system(size: 12)).padding(.top, 2)
                        }
                        Spacer(minLength: 0)
                        if note.id == 0 { Landscape().frame(width: 94, height: 61).clipShape(RoundedRectangle(cornerRadius: 8)) }
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(ink.quiet)
                    }.frame(minHeight: 61).padding(.vertical, 12).padding(.horizontal, 10).contentShape(Rectangle())
                }.buttonStyle(Press(tone: .plain)).padding(.horizontal, -10).accessibilityLabel("Open \(note.title)")
                Line()
            }
            if model.results.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Detail("No sample notes match that search. Try “lake” or “pasta”.")
                    Action("Show All Samples") { model.query = ""; focused = true }
                }.padding(.vertical, 20)
            }
            if !model.notesVerified && !firstLaunch {
                HStack(spacing: 8) {
                    Detail("These samples are separate from your Apple Notes.")
                    Spacer()
                    Action("Notes Access", "lock", .mild, small: true) { model.navigate(.access) }
                }.padding(.top, compact ? 10 : 23)
            } else if model.notesVerified {
                HStack(spacing: 10) {
                    if model.flow == .installer { Action("Connected Apps", "square.grid.2x2") { model.navigate(.apps) } }
                    if model.canSetUpEditor || model.editorEnabled { Action("Editor", "square.and.pencil") { model.navigate(.editor) } }
                    Spacer()
                    Action("Done", nil, .quiet, run: close)
                }.padding(.top, compact ? 10 : 23)
            }
        }
    }
}

struct NotePane: View {
    let model: SetupModel
    let note: ExampleNote
    @Environment(\.colorScheme) var scheme
    var ink: Ink { Ink(scheme) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "folder").foregroundStyle(ink.accent)
                Text(note.folder)
                Spacer()
                Text(note.date)
            }.font(SetupType.caption).foregroundStyle(ink.quiet)
            Heading(note.title).padding(.top, 18)
            Text(note.intro).font(SetupType.reading).lineSpacing(4).fixedSize(horizontal: false, vertical: true).padding(.top, 13)
            if note.id == 0 {
                Landscape().aspectRatio(3.11, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 14)).padding(.top, 21)
            } else {
                Text(note.detail).font(SetupType.reading).lineSpacing(4).fixedSize(horizontal: false, vertical: true).padding(.top, 18)
            }
            Subhead(note.heading).padding(.top, 24).padding(.bottom, 7)
            ForEach(Array(note.list.enumerated()), id: \.offset) { index, text in
                let checked = model.tasks[note.id, default: []].contains(index)
                Button {
                    if checked { model.tasks[note.id, default: []].remove(index) }
                    else { model.tasks[note.id, default: []].insert(index) }
                } label: {
                    HStack(spacing: 10) {
                        Circle().fill(checked ? ink.gold : .clear).frame(width: 18, height: 18)
                            .overlay {
                                if checked { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.black) }
                                else { Circle().strokeBorder(ink.quiet.opacity(0.76), lineWidth: 1.4) }
                            }
                        Text(text).font(SetupType.reading).foregroundStyle(checked ? ink.quiet : ink.face)
                    }.frame(height: 30).padding(.horizontal, 6)
                }.buttonStyle(Press(tone: .plain)).padding(.leading, -6)
                    .accessibilityLabel(text).accessibilityValue(checked ? "Checked" : "Unchecked")
            }
            HStack(spacing: 11) {
                Capsule().fill(ink.gold).frame(width: 3)
                Text(note.tail).font(SetupType.reading).foregroundStyle(ink.body).lineSpacing(3)
            }.fixedSize(horizontal: false, vertical: true).padding(.top, 21)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TerminalPane: View {
    let model: SetupModel
    var compact = false
    @Environment(\.colorScheme) var scheme
    var ink: Ink { Ink(scheme) }
    static let examples = [("List recent notes", "list --limit 5"), ("Search for a word", "search lake"), ("Find checklists", "list --has checklist")]
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Heading("Terminal")
            Detail("Try a command on the sample notes. Your own notes stay private.").padding(.top, 10)
            HStack(spacing: 6) {
                ForEach(Self.examples.indices, id: \.self) { idx in
                    Action(Self.examples[idx].0, nil, model.command == idx ? .mild : .quiet, small: true) {
                        model.command = idx; model.ranExample = false
                    }.accessibilityAddTraits(idx == model.command ? .isSelected : [])
                }
            }.padding(.top, compact ? 12 : 24)
            VStack(alignment: .leading, spacing: compact ? 10 : 14) {
                HStack(spacing: 9) {
                    Text("❯").foregroundStyle(ink.gold)
                    Text("notescli \(Self.examples[model.command].1)")
                }
                if model.ranExample {
                    ForEach(ExampleNote.examples.filter { model.command != 1 || $0.matches("lake") }) { note in
                        HStack(spacing: 20) {
                            Text("#\(203 - note.id)").foregroundStyle(ink.gold)
                            Text(note.title).frame(width: 185, alignment: .leading)
                            Text(note.folder).foregroundStyle(.white.opacity(0.65))
                        }
                    }
                }
            }.font(.system(size: 13, design: .monospaced)).padding(compact ? 16 : 22).frame(maxWidth: .infinity, minHeight: compact ? 134 : 178, alignment: .topLeading)
                .foregroundStyle(.white).background(Color(rgb: 0x121316), in: RoundedRectangle(cornerRadius: 14)).padding(.top, compact ? 10 : 14)
            Action(model.ranExample ? "Clear Output" : "Try Example", model.ranExample ? "eraser" : "play.fill", model.ranExample ? .mild : .main) { model.ranExample.toggle() }.padding(.top, compact ? 10 : 17)
            Line().padding(.vertical, compact ? 13 : 25)
            if model.canShowCommand {
                Subhead(model.operations.preview ? "Try fictional data in Terminal" : "Use the installed command")
                Detail(model.operations.preview ? "This command uses a separate set of fictional notes." : "After granting access, paste this command into Terminal to use your Apple Notes.").padding(.top, 9)
                HStack(spacing: 12) {
                    Text(model.terminalCommand).font(.system(size: 12.5, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Action(model.copied == model.terminalCommand ? "Copied" : "Copy Command", "doc.on.doc", .mild, small: true, run: model.copyCommand)
                }.padding(.top, compact ? 10 : 15)
            }
            if !model.notesVerified { NeedsPermission(model: model).padding(.top, compact ? 10 : 20) }
        }
    }
}
