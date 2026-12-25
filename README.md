# Notes CLI

Search Apple Notes from Terminal, edit a note with an AI assistant, or keep a folder in sync with Markdown files. Notes CLI runs on macOS 14 or later on Apple silicon and Intel.

![A fictional Notes library with folders, saved searches, recent activity and an open note](docs/images/notes-widget-desktop.png)

[Install](docs/install.md) | [Commands](docs/commands.md) | [Connect an AI app](docs/mcp.md) | [Compare read speeds](docs/comparison.md)

## Get started

**On a Mac:** [Download Notes CLI for Mac](https://github.com/saikrishnabolla/NotesCLI/releases/download/v1.2.0/notescli-1.2.0-macos-universal.dmg). Open the disk image, drag **Notes CLI** to **Applications** and open it there. Try the sample notes or choose **Start Notes CLI** to [connect Apple Notes](docs/install.md#finish-setup). App connections and the editor are optional.

**For Terminal:** Install with Homebrew to run `notescli` by name:

```sh
brew install saikrishnabolla/notescli/notescli
notescli onboard
notescli list --limit 5
```

`notescli onboard` opens Notes CLI Setup for any remaining permission steps. To choose which apps can read or edit notes, open **Notes CLI** from Applications or run `notescli onboard --window`.

These docs follow the code in this checkout. Older releases may lack the window and some commands below. See the [install guide](docs/install.md) for source builds, permissions and removal.

### Try it without access to your notes

```sh
notescli list --backend fake --limit 2
notescli search coffee --backend fake --json
notescli show id:shopping --backend fake --format markdown
```

These examples use two fictional notes. The search finds **Shopping**, which contains “Apples, coffee, and bread.”

## Find notes

Use plain text for a quick lookup. For repeated searches, `--index` builds a local search database and updates it when Notes changes.

```sh
notescli search "project plan"
notescli search 'folder:"Work" AND checklist:open' --save-as "Work to do"
notescli search --saved "Work to do" --group-by tag
notescli search 'modified:last-week AND has:pdf|scan' --index --json
```

Indexed results show how many notes matched and how many bodies were locked or unavailable. Use `notescli search --suggest` for filters based on your own folders and tags. The [command reference](docs/commands.md#search) explains date filters, spelling suggestions and paging.

## Work with an AI assistant

Start with read-only access. This example connects Codex and limits it to the Essential tools:

```sh
notescli mcp install --client codex --mode essential --read-only
notescli mcp status --client codex
```

Restart the app and ask it to find notes you edited last week. Connected apps can read your note content. Check their privacy settings before sharing sensitive notes.

Apps that support the interactive workspace can show folders, tags, saved searches, tables and checklists. You can select paragraphs to share. With edits enabled, review the text before saving. Before moving a note, check the destination folder and account. If the note has changed, reload it and review again.

![Reviewing a proposed change to a fictional note](docs/images/notes-widget-proposal.png)

See [AI app setup](docs/mcp.md) for other clients, tool choices, uploads and access limits.

## Import, export and sync Markdown

Preview a report before saving it. Run the second command only when you're ready to create the note.

```sh
notescli report create --title "Weekly research" --file report.md --dry-run
notescli report create --title "Weekly research" --file report.md
```

Tables and checklists are still editable in Apple Notes. The [sample report](docs/examples/research-report.md) shows what you can do with images, links, and diagrams, too.

Export with attachments, design a Markdown template with a sample note, or preview a two-way sync. Even a sync preview needs [full Notes access for your terminal](docs/install.md#finish-setup).

```sh
notescli export --out notes-export --attachments
notescli export --edit-template
notescli sync ./work-notes --folder Work --dry-run --json
```

![The Mac template editor with fields and a live preview](docs/images/template-editor.png)

## Check a change or recover an earlier copy

Rich edits use private Apple software that can change with macOS updates. Keep a backup and run `notescli engine doctor` after updating. If a write reports `unknown`, check the note and the journal before trying again.

```sh
notescli history NOTE_ID
notescli diff NOTE_ID
notescli journal list --limit 10
```

`notescli undo NOTE_ID` restores a copy saved by Notes CLI. History covers changes for which Notes CLI kept a snapshot. See [recovery and sync](docs/commands.md#recovery-and-sync) for the limits.

## Common commands

Run `notescli` in Terminal to see the command menu and your five most recently edited notes. For scripts and agents, use `--json` where supported. See [output exceptions](docs/commands.md#global-options).

```sh
notescli accounts --json
notescli folders --tree
notescli list --limit 20 --json
notescli show '#8800' --format markdown
notescli recent 10 --json
notescli pinned --limit 20
notescli capabilities --json
notescli add "Meeting notes" --body "# Notes"
notescli append NOTE_ID --body "Follow up Friday"
notescli diagram add NOTE_ID --file system-flow.html
notescli checklist add NOTE_ID "Follow up Friday"
```

See the [command reference](docs/commands.md) for examples. Run `notescli --help` for the full list of commands in your version.

## More

- Run `notescli editor` to add slash commands, a formatting toolbar and search inside Apple Notes. Use `notescli editor --help` to see the options.
- Try the [offline workspace demo](docs/mcp.md#try-the-workspace-with-fictional-notes) or [run the tests and benchmarks](docs/install.md#test-a-checkout).
- Check [which Apple Notes features work](docs/APPLE-NOTES-FEATURES.md), including limits on editing and recovery.

[MIT License](LICENSE)
