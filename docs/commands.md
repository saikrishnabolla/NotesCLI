# Command reference

This reference follows the source tree. Check `notescli --version` and `notescli help COMMAND` for the options in an installed release.

`notescli report create --title TITLE --file REPORT.md [--folder FOLDER] [--tags TAGS] [--replace]` creates and verifies a note with a new ID. With `--replace`, Notes CLI then deletes the old note with the same title in the target folder, if one exists. If deletion returns `unknown`, Notes CLI keeps the new note. Check both notes before retrying.

If verification fails, Notes CLI tries to remove the partial note. On `report_rollback_failed`, check for it in Notes before retrying.

Markdown may include local or HTTPS images, bare-URL preview cards, native tables, tags, checklists, attachments, citations and dividers. Reports render `svg`, `diagram`, `html diagram` and `mermaid` fences. If a diagram fails to render, its source stays as code. Plain `html` fences always stay as code.

## Global options

```text
--backend <backend>  Backend: default or fake. Also accepts NOTESCLI_BACKEND.
--engine <engine>    Write engine: scripting or native. Also accepts NOTESCLI_ENGINE.
--read-only          Block changes to Apple Notes. Exports can still write local files.
--json               Print JSON where supported. Errors go to stderr.
--quiet              Suppress non-essential human output. Errors still print.
--version            Show the version.
-h, --help           Show help information.
```

Use `--backend fake` to try two fictional notes. Each command starts with a fresh copy of those notes. The sample index, saved searches, edit history, anchors and editor settings stay in `~/.notescli-fake`. Files you export still go to the path you choose. Setup can show a preview. Commands that manage real connections, permissions or the background app require `--backend default`.

For `mcp install`, `--json` works only with `--client tailscale`. Local installs print text. For a transcript in JSON, use `notescli recording transcript <ref> --format json`.

A note reference can be `#123`, a UUID, Core Data ID, short ID such as `n123`, bare numeric ID such as `123`, or an exact title. `#123` and `123` also match a note titled exactly `#123` or `123`; when they match one note by number and another by title, the command fails with `ambiguous_reference` and lists both. Use `id:123` (or `n123`) to match only the note number or ID, and `title:#123` to match only the exact title. Numbers come from Notes' stable `Z_PK` value and appear as `#ID` in human listings and `number` in JSON.

With no command, a terminal shows the Notes CLI home screen and the titles of five recently edited notes. `notescli --no-recent` or `NOTESCLI_HOME_RECENT=0` hides the titles. Redirected output shows plain help. `notescli --json` returns the home data as JSON; each recent note has only its number, title, folder, and modified date.

## Read commands

```text
notescli accounts [--set-default <account>]
notescli folders [--account <account>] [--tree]
notescli list [--folder <folder>] [--account <account>] [--pinned]
              [--tag <tag>] [--since <since>] [--until <until>]
              [--has image|audio|pdf|scan|drawing|table|checklist|link|file]
              [--cursor <cursor>]
              [--limit <limit>] [--sort modified|created|opened|title|display]
              [--include-deleted]
notescli show <ref> [--format markdown|text|html|json|outline] [--no-attachments]
notescli show-many <refs> ... [--format markdown|text|html|json]
notescli search <query> [--folder <folder>] [--limit <limit>]
                [--has image|audio|pdf|scan|drawing|table|checklist|link|file]
                [--cursor <cursor>] [--fuzzy | --index] [--rebuild]
                [--group-by folder|tag|kind] [--save-as <name>]
notescli search --saved <name> [--group-by folder|tag|kind] [--limit <limit>] [--cursor <cursor>]
notescli search --list-saved | --forget <name> | --suggest
notescli tags
notescli recent [<n> | --limit <n>]
notescli pinned [--limit <limit>]
notescli capabilities
notescli fetch <ref> | --all [--wait <seconds>]
notescli index [--rebuild] [--background | --status | --cancel]
notescli benchmark [--count 1000] [--json]
notescli stats
notescli count [--folder <folder>] [--account <account>] [--include-deleted]
notescli selection
notescli deeplink <ref>
notescli backlinks <ref>
notescli collaboration activity <ref> [--limit <1-500>]
notescli attachments <ref> [--save <directory> | --preview <directory>]
notescli table show <ref> [--attachment <id>] [--format markdown|json|csv]
notescli anchor add <ref> (--heading <text> | --offset <utf16-offset>)
notescli anchor list [<ref>]
notescli anchor resolve <id>
notescli anchor prune
notescli wait-sync <ref> [--timeout <seconds>]
notescli raw <ref>
notescli deleted
notescli smart-folders [--evaluate]
notescli ocr <ref> [--attachment <id>] [--language <language> ...] [--title <title>]
notescli help [<command>]
notescli open <ref>
notescli open <account> --account
notescli open <folder> --folder
notescli open <note> --attachment <id> [--reveal]
```

`recent` defaults to 10 notes. `list` excludes Recently Deleted unless you pass `--include-deleted`. `list` and `search` return an opaque `nextCursor` in JSON when more results exist. Pass it back with `--cursor`; it stores the sort key and note ID instead of an offset.

For an unfiltered first page with a limit of 1 to 500, `list` and `recent` can read just the needed rows from a private database copy. `show` also tries this for supported references. Other requests can use the complete snapshot. Set `NOTESCLI_DISABLE_DIRECT_READS=1` to check the same command with the full reader. Neither reader opens the live database for writing.

`show --format outline` returns a heading tree with UTF-16 offsets. Anchors are stored in `~/Library/Application Support/NotesCLI/anchors.sqlite` and relocate from a saved text fingerprint after edits. `wait-sync` succeeds only after the store reports that the latest local version reached iCloud and no save flags remain.

`collaboration activity` is read-only. It returns the stored activity blob and each reachable event with byte counts, SHA-256 hashes, bounded base64, and JSON only when the raw payload parses as JSON. Unknown and future event formats stay raw.

Attachment previews are PNG files: resized images, the first video frame, or the first PDF page. Classic `com.apple.drawing` strokes render as SVG when stroke data is present. If decoding fails, the attachment keeps its raster fallback path. Mention output includes the stored participant name, email, and user ID when available.

## Search

```sh
notescli search coffee --backend fake
notescli search 'tag:"shopping" AND coffee' --backend fake --index --json
notescli search --suggest
notescli search 'folder:"Trip plans" AND (has:pdf OR has:scan)' --save-as Receipts
notescli search --saved Receipts --group-by folder
notescli search --list-saved
notescli search --forget Receipts
```

Plain search checks titles, snippets, body text and searchable attachment text. `--fuzzy` scores similar plain text. Use `--index` for the filter language below. `--rebuild`, `--save-as`, `--saved` and `--group-by` also select the index. Keep any folder or attachment filter inside a query you want to save.

| Find | Example |
| --- | --- |
| A phrase in a title | `title:"project plan"` |
| An exact tag or a folder name with spaces | `tag:"weekend" OR folder:"Trip plans"` |
| A scan or PDF | `has:pdf\|scan` |
| At least one unfinished item | `checklist:open` |
| At least one checked item | `checklist:completed` |
| All items checked | `checklist:complete` |
| Long, unpinned notes | `words:>250 AND NOT pinned:true` |
| Entries edited in a local calendar period | `modified:yesterday`, `modified:this-week`, `modified:last-month` |
| Entries created in the last seven days or on a date | `created:7d`, `created:2026-10-05` |
| Locked notes by public metadata | `locked:true` |

Quote the entire query in the shell. Use `AND`, `OR`, `NOT` and parentheses to combine filters. Calendar periods use the Mac's local time zone. `today`, `yesterday`, `this-week`, `last-week`, `this-month` and `last-month` use calendar boundaries. `7d` counts back seven 24-hour periods.

With `--json`, plain and fuzzy searches return `notes`. Indexed searches return `hits` and `coverage`. When Notes Automation provides limited access, the response sets `fidelity` to `"limited"`. Read the search fields under `result` and check `unavailableFields` for missing data.

Check `indexedNotes`, `matchingNotes`, `lockedBodies`, `unavailableBodies` and `usedTypoFallback` in `coverage` before treating an indexed search as complete.

If a simple indexed query has no exact matches, Notes CLI can try similar spellings. With `--group-by`, `groups` counts matches across all pages. A note with several tags can count in more than one group.

The index contains searchable note text in `~/Library/Caches/NotesCLI/index.sqlite`. Saved searches live separately in `~/Library/Application Support/NotesCLI/searches.json` and survive an index rebuild. `--backend fake` keeps the sample index, saved searches and job state in `~/.notescli-fake`. `--read-only` blocks saving and forgetting searches. Indexed reads can still refresh the cache.

## Note writes

```text
notescli add [<title>] [--folder <folder>] [--body <body> | --stdin | --file <file>]
             [--attach <file> ...]
notescli append <ref> (--body <body> | --stdin)
notescli edit <ref>
notescli rename <ref> <title>
notescli move <ref> <folder>
notescli delete <refs> ... [--yes]
notescli prepend <ref> (--body <body> | --stdin)
notescli insert-under-heading <ref> <heading> (--body <body> | --stdin)
notescli replace-section <ref> <heading> (--body <body> | --stdin)
notescli replace-text <ref> <find> <replacement>
notescli clip <url> [--folder <folder>]
```

`add` opens `$EDITOR` when no body source is given. `add --attach` uses the native engine and creates the note and attachments in one save. Native `edit` preserves attachments named by `notescli-attachment:ID`; scripting `edit` still refuses attachment loss. `delete` moves notes to Recently Deleted.

### Write options and results

Notes CLI uses the native engine by default. Commands without a native implementation use scripting. You can select `--engine scripting` when the command supports it. To change a shared note, use the native engine and `--allow-shared`. You also need permission to edit the note in Apple Notes.

Commands such as `append` and `replace-text` accept `--dry-run`, `--idempotency-key`, `--write-folders`, `--if-modified`, `--expect-revision`, `--allow-shared`, `--wait-sync` and `--sync-timeout`. Where supported, `--allow-attachment-loss` permits a body rewrite that can remove attachments.

Use `notescli show id:NOTE_ID --json` to read a note and its `revision`. `show-many --json` returns a revision for each note. Copy that value into `--expect-revision` for both the preview and the approved write. If the note changes, the command stops with `stale_note`. Read the note and review the edit again. Use only one of `--expect-revision` and `--if-modified`.

Check `notescli COMMAND --help` before using these options. Of the flags above, `sync` and `file pull` accept only `--dry-run`. `anchor add` and `anchor prune` accept none of them.

With `--json`, `append` reports the `engine` and, when available, the `operationID`. If `--wait-sync` times out after a verified local write, `append` returns `syncPending: true`. [Import](#import) reports sync status separately for each note.

## Folder writes

```text
notescli folder create <name> [--parent <parent>] [--account <account>]
notescli folder rename <ref> <name>
notescli folder move <ref> [<parent>] [--account <account>]
notescli folder delete <ref> [--yes] [--expect-count <count>] [--dry-run]
notescli folder exists <path>
notescli folder sort <ref> [--by default|modified|created|title] [--direction newest|oldest|ascending|descending]
notescli folder group-by-date <ref> [--enabled true|false]
notescli smart-folder create <name> --tags <a,b> --match any|all
notescli smart-folder rename <ref> <name> --expected-count <count>
notescli smart-folder edit-rules <ref> --query-json <json> --expected-count <count>
notescli smart-folder edit-typed <ref> --expected-count <count> [typed filters]
notescli smart-folder delete <ref> --expected-count <count>
```

Preview a move with `notescli folder move Drafts Archive --account Work --dry-run --json`. Pass an account name or ID with `--account` to look up both folders in that account. Omit `Archive` to move `Drafts` to the account root. You can't move a folder between accounts or into one of its own subfolders.

Deleting a folder moves its notes to Recently Deleted. In Apple Notes, `folder delete` requires `--expect-count <count>` if the folder contains notes or subfolders, even with `--dry-run`. Count all active notes in the folder and its subfolders. If it contains only empty subfolders, use `--expect-count 0`.

## Rich writes

These commands use the default native engine unless a scripting path is listed:

```text
notescli checklist add|toggle|check-all|uncheck-all|clear-done|list ...
notescli checklist auto-sort [--enabled true|false]
notescli pin <ref>
notescli unpin <ref>
notescli tag add|remove|rename|delete ...
notescli link add <ref> <target> [--text <text>] [--paragraph-id <uuid>] [--paragraph-name <name>]
notescli link add-url|list ...
notescli text insert|delete|replace|find ...
notescli format paragraph|inline|divider|math|mention ...
notescli math evaluate <expression>
notescli math insert-result <ref> <expression> [--position <position>]
notescli attach <ref> <path> [--position <position>] [--view <view>]
notescli attach <ref> --pasteboard [--position <position>] [--view <view>]
notescli map add <ref> <https://maps.apple.com/...> [--position <position>]
notescli scan add <ref> <image> ... [--position <position>]
notescli settings show
notescli settings sort [--set modified|created|title]
notescli settings group-by-date [--enabled true|false]
notescli settings default-text-size [--points 10|12|14|18|24]
notescli settings resume-quick-note [--enabled true|false]
notescli settings auto-convert-tags [--enabled true|false]
notescli settings default-style [--set title|heading|subheading|body]
notescli settings query-date-grouping [--enabled true|false]
notescli settings auto-format-markdown [--enabled true|false]
notescli settings dark-backgrounds [--enabled true|false]
notescli settings show-note-count [--enabled true|false]
notescli settings view
notescli attachment delete <ref> <attachment-id>
notescli link capture <ref> <url> [--title <title>] [--position <utf16-offset>]
notescli recording add <ref> --file <audio> [--transcribe | --transcript-file <json>] [--title <title>] [--locale <locale>]
notescli recording create --folder <folder> --title <title> --file <audio> [--transcribe | --transcript-file <json>] [--locale <locale>]
notescli recording transcribe-file --file <audio> --output <json> [--locale <locale>]
notescli recording transcribe <ref> [--attachment <id>] [--locale <locale>] [--transcript-file <json>]
notescli recording transcript <ref> [--format text|srt|vtt|json]
notescli recording clear-summary <ref> <attachment-id>
notescli drawing add <ref> --svg <file> [--ink pen|marker|pencil|monoline]
                [--width <width>] [--color <hex>] [--bw] [--size <width>x<height>]
                [--fit contain|stretch] [--fill outline|hatch]
notescli drawing create --folder <folder> --title <title> --svg <file> [drawing options]
notescli drawing export <ref> [--attachment <id>] [--format svg|png] [--output <file>]
notescli handwriting recognize <ref> --attachment <id> [--locale <locale>] [--persist]
notescli handwriting set <ref> --attachment <id> (--text <text> | --clear)
notescli paper add <ref> <pdf-or-image> [--subtype pdf|scan] [--position <position>]
notescli paper regenerate-fallback <ref> --attachment <id>
notescli table create|set|format-cell|add-row|add-column|remove-row|remove-column|convert-to-text ...
notescli duplicate <ref> [--title <title>]
notescli restore <ref> [--folder <folder>]
notescli write <ref> (--body <body> | --stdin | --file <file>) [--backup]
```

`link add-url --card` creates a native URL preview. `link capture` creates the native Synapse web attachment used for Share-sheet links. File and pasteboard attachments are copied to private temporary storage, hashed, and checked against the stored media. `map add` accepts only Apple Maps HTTPS URLs.

Scan commands create and edit ordered native scan galleries; crop still lacks visible Mac/iPhone/PDF proof. Local scans accept up to 200 MB. MCP `scan_add` accepts up to 3 MB of decoded image data so requests fit the 4 MiB transport limit.

Recording input is converted to M4A with AVFoundation. `recording transcribe-file` writes timed JSON without opening Notes. `--transcript-file` imports that JSON into a native Notes transcript; each segment's `fragment` index picks the audio fragment it belongs to, and 0 is the default. `recording transcribe` transcribes each fragment of a recording in order. Readback checks each segment's text, timing, speaker, and fragment. On-device transcription stays on the Mac.

Drawing commands convert SVG paths and shapes to editable `com.apple.paper` PencilKit strokes. PNG export requires `--output`; SVG prints to standard output when no output path is set.

Settings commands read and write Notes' container preference files and verify the stored value. `settings view` reads the list or gallery mode Notes last saved for its main window; it cannot change it.

## Import

Preview the files or folders with `notescli import --dry-run`. Choose the destination with `--folder`. Use `--mode combined` for one note or `--mode separate` for one note per file.

```sh
notescli import --dry-run --json --folder "Careers > Systems" --mode combined -- ~/Desktop/guide.html ~/Desktop/guide.pdf
```

Check the proposed notes and warnings. Set `import_token` to the preview's `token` value. Pass it with `--expect-plan` so Notes CLI stops if the plan changes before you write:

```sh
notescli import --json --folder "Careers > Systems" --mode combined --expect-plan "$import_token" --wait-sync -- ~/Desktop/guide.html ~/Desktop/guide.pdf
```

The import receipt lists `localVerification` and `cloudSync` for each note in `notes`. It omits `engine`, `operationID` and `syncPending`. If `--wait-sync` times out, `cloudSync` is `"unconfirmed"` even when `localVerification` is `"verified"`. Without a sync check, `cloudSync` is `"not_checked"`.

To attach the original files below an existing note's title, use `--into <ref>` with the folder that contains the note. Preview this change with:

```sh
notescli import --dry-run --json --folder "Careers > Systems" --into '#7356' -- ~/Desktop/guide.pdf
```

Notes CLI skips exact repeats of unchanged imports. If it finds a possible overlap, it requires a preview and leaves the earlier note in place. HTML imports are static; remote images stay links. Folder imports skip hidden files, symlinks, and app packages. Attachments can be up to 512 MB each, subject to Notes and iCloud limits.

## Diagrams

```text
notescli diagram add <note> --file <diagram.svg|diagram.html|diagram.mmd>
        [--as image|drawing] [--width <pixels>] [--scale 2|3]
        [--background white|transparent|auto] [--dark]
notescli diagram create --folder <folder> --title <title> --file <diagram.svg|diagram.html|diagram.mmd>
        [--as image|drawing] [--width <pixels>] [--scale 2|3]
        [--background white|transparent|auto] [--dark]
notescli diagram export <note> --output <file> [--attachment-id <id>]
```

Image mode is the default. SVG and HTML render without JavaScript or access to local files or the network. Mermaid needs the official Mermaid 12.3.0 `mermaid.min.js` at `~/Library/Application Support/NotesCLI/mermaid.min.js`. Notes CLI checks its hash and runs it in isolation; the installer does not include it. The PNG contains the original SVG, HTML, or Mermaid source. Use `diagram export` to recover it, and pass `--attachment-id` when a note has more than one diagram.

`--background auto` keeps an opaque source background. A transparent source gets a white fallback, or a dark fallback with `--dark`. Notes does not invert images in dark mode. `--background transparent` clears the page background but leaves any background drawn inside the SVG. `--as drawing` accepts SVG and converts its supported shapes and paths to editable Paper strokes at the requested width. Outline text before conversion because SVG text nodes are not PencilKit strokes.

## Recovery and sync

```text
notescli exists <ref>
notescli history <ref>
notescli diff <ref> [<snapshot>]
notescli undo <ref>
notescli revert <ref> [<snapshot>]
notescli journal list [--limit <limit>]
notescli journal resolve [<operation-ids> ...]
notescli sync <directory> --folder <folder> [--propagate-deletes] [--dry-run]
notescli sync-daemon <directory> --folder <folder> [--interval <seconds>]
notescli watch [--folder <folder>]
notescli file pull <note> <path> [--dry-run]
notescli file push <path> [--dry-run] [--expect-revision <revision>] [--expect-file-sha256 <checksum>]
notescli file diff <path>
```

`sync`, `sync-daemon` and `file` use the permissions of the terminal or app that runs them. Folder sync and `file push` need [full Notes access](install.md#finish-setup), even for previews. Automation alone can't check attachments or sharing. Before folder sync changes or deletes an existing note, it saves a backup you can find with `notescli history <ref>`.

Preview a sync with `notescli sync ./work-notes --folder Work --dry-run --json`. Use `--json` to see full paths and messages. Check the paths and any new folders, then remove only `--dry-run`. Notes CLI checks both copies again. Keep `.notescli-sync.json` in the directory. It contains the last shared text and the account and folder IDs. Use `notescli sync status --dir ./work-notes` to check for changes.

If two accounts have a folder with the same name, use `notescli folders --json` to find the folder ID. Pass that ID to `--folder` on the first sync. The sync covers that folder and its subfolders in one account. If a tracked note moves outside that folder, the folder ID changes or a file's `notes-id` conflicts with the history, Notes CLI stops so you can check both copies.

By default, deleting one copy causes the next sync to restore it from the other. To remove the other copy too, include `--propagate-deletes` in both the preview and the sync. This moves notes to Recently Deleted and **removes local files from disk**. If the remaining copy changed, sync reports a conflict. Check both copies before deciding which to keep.

Sync keeps custom Markdown header fields. When both copies change the same lines, sync marks the conflict in the file and leaves the note alone. Resolve the marked lines before syncing again. If a write can't be confirmed, check both copies and keep the history file. Notes CLI checks the previous result before trying another write.

For one note, start with `notescli file pull <note> <path>` and a new Markdown file. Keep the `notes-id` field and the `.notescli` folder beside the file. Notes CLI uses them to identify the note and compare both copies with the last version they shared.

If you lose the `.notescli` folder, a pull can rebuild the sync history when the note ID and text still match. If the text differs or the ID is missing, pull to a new path so you can compare the two files. A push from a file with `notes-id` but no history treats the file as a new edit and can replace newer text in Notes. Compare both copies first.

Use the file itself for `pull`, `push` and `diff`. These commands refuse symbolic links and duplicate `notes-id` fields. A pull won't replace an unrelated draft. When Notes CLI updates the file, it keeps extra header fields such as `editor` and `labels`.

Run `notescli file diff <path>` to check which copy changed. Preview a push with `notescli file push <path> --dry-run --json`. Check the proposed action. To push only the versions you reviewed, pass the returned `revision` to `--expect-revision` and `fileSHA256` to `--expect-file-sha256`. The checksum covers the entire Markdown file, including its header.

Save your edits before starting a pull or push. Wait for it to finish before saving again. Notes CLI checks the file before replacing it, but another editor can still save in the brief gap between those steps. That edit could be lost.

If both copies changed the same lines, a push writes conflict markers to the file and leaves Notes alone. Resolve the marked lines before pushing again.

If the file or note changes during review, `stale_file` or `stale_note` stops the push. Check both copies again. If the result says `pending`, read its message: Notes may already have saved a change while you edited the file. When the message asks you to merge, run `notescli file pull <note> <path>` before pushing again. If Notes CLI can't verify the earlier write or lacks the original text for a merge, pull to a **new file** and compare the two copies.

`history` lists copies saved by Notes CLI. `diff` compares one with the current note. If a write reports `unknown`, check the note and `journal list` before repeating it. Apple Notes does not expose a full history of edits made in other apps.

`undo` and `revert` accept a note reference for snapshots or a journal operation ID for a recorded setting or Smart Folder rule preimage.
Snapshots with native-only features use the native engine. Pass `--allow-downgrade` with `--engine scripting` to permit scripting conversion. Native restore recreates missing scans and markup, recordings and fragments, Paper documents, multi-canvas System Paper, modern and classic drawings, rich links, maps, tables, table-cell inline objects, paragraph links, PDFs, images, and files, including types without a canonical extension. It preserves paragraph and checklist UUIDs, restores private payloads, remaps attachment IDs, and verifies structure and archived bytes through fresh native and database reads. Paper verification compares the drawing assets and their semantic contents because Notes rewrites its CRDT and database bytes. A failed Paper restore purges only the newly created files when the guard proves ownership, but still reports an `unknown` result. Unknown future attachment graphs are refused.

## Export

```text
notescli export [--out <out>] [--folder <folder>]
                [--format markdown|html|json|ndjson|sqlite|zip|pdf|docx|rtf|epub|bear|joplin|quiver]
                [--attachments | --no-attachments] [--embed-media] [--template <template>]
                [--filename <template>] [--obsidian] [--prune]
                [--combine] [--scans-pdf]
                [--order display|modified|created|title]
notescli export --edit-template [--template <template>]
```

The default output directory is `notes-export`. Exports include attachments by default. `--combine` writes one PDF per folder. EPUB writes one book per folder. Export order defaults to Notes display order.

### Markdown templates

```sh
notescli export --edit-template
notescli export --edit-template --template ./report.md
notescli export --out notes-export --template ./report.md --filename '{{title}}-{{id}}'
```

The editor uses a fictional note. Choose a starter template, insert fields and save the file. Run the export separately. `--template` treats an existing file as a template and any other value as literal text. Check the path first: a typo can produce a file containing just that path.

The fields are `{{title}}`, `{{body}}`, `{{folder}}`, `{{tags}}`, `{{created}}`, `{{modified}}`, `{{id}}` and `{{account}}`. Include `{{body}}` to export note text. An inserted value such as `{{title}}` inside a note stays literal. The live preview limits templates to 64 KB. If the preview exceeds 256 KB, select **Markdown** to see the full text.

## Setup and diagnostics

```text
notescli onboard [--check-only] [--skip-permission-guide]
notescli onboard --window [--read-only] [--backend fake]
notescli permissions [--only automation|camera|speech]
notescli doctor
notescli doctor --native [--canary]
notescli engine doctor
notescli capabilities
notescli host install|status|restart|uninstall
notescli uninstall [--dry-run] [--keep-config]
notescli completion [zsh|bash|fish]
notescli editor [--help]
notescli editor --save-settings [<editor options>]
notescli editor --show-settings
notescli editor --check-for-updates
notescli editor --login enable|disable|status
notescli editor --open-accessibility | --export-logs
```

`setup` is an alias for `onboard`. On a local Mac, `onboard` opens Notes CLI Setup for Notes access and the optional editor. Use `--window` or open Notes CLI from Applications to include app connections and removal. `--skip-permission-guide` runs setup without opening the window or offering the editor. `--check-only` reports readiness without changing settings. `permissions --only` requests one permission. See [installation](install.md).

`notescli doctor --native` checks compatibility with macOS. Adding `--canary` performs a **live write**: it creates, checks and deletes a test note in your Apple Notes library. See [After a macOS update](install.md#after-a-macos-update).

`editor` adds a selection toolbar, slash commands, Markdown shortcuts, and ⌘P search to Apple Notes. Matches in note text show a short excerpt with the matching words in bold. Use Aa for paragraph styles. Open … for copy and backlink actions or choose Customize Toolbar to change the layout. A plain `editor` launch saves these changes; a launch with options keeps them for that run. The bottom-right bar offers Copy Markdown, Copy Note Link, and Backlinks without a text selection. Hide it with `--no-note-actions-bar`. Use `--menu-bar-icon` to add Search, Check for Updates, and Quit to the menu bar. Use `--automatic-update-checks` to check GitHub at startup and daily without installing anything. Both options are off by default. The editor runs until you press Control-C and needs Accessibility access for the on-screen controls. `editor --save-settings --no-markdown-shortcuts` saves that choice for the next plain `editor` launch. Passing options without `--save-settings` uses them for one run, starting from defaults. To reset, run `editor --save-settings` without options.

The editor is off by default. Choose **Enable Editor** in setup to start it now and at login with your saved settings. If setup asks for Accessibility, allow **Notes CLI** in System Settings, then choose **Try Again** in the same setup window.

From Terminal, run `notescli editor --login enable`. If macOS denies access, `notescli editor --open-accessibility` opens the instructions and System Settings without starting the editor. Allow **Notes CLI**, then run `notescli editor --login enable` again. `notescli editor --login disable` stops the editor and leaves the Notes CLI background service running.

## MCP

The Model Context Protocol (MCP) lets an AI app call Notes CLI tools. See [client setup, available tools and permissions](mcp.md).

```text
notescli mcp [--mode essential|standard|advanced] [--read-only] [--allow-native]
notescli mcp install [--client claude-code|claude-desktop|codex|cursor|vscode|tailscale|all | --detected]
                     [--mode essential|standard|advanced] [--read-only | --allow-native] [--write-folders FOLDERS]
notescli mcp uninstall [--client claude-code|claude-desktop|codex|cursor|vscode|tailscale|all] [--dry-run]
notescli mcp status [--client claude-code|claude-desktop|codex|cursor|vscode|tailscale|all]
notescli mcp token show|rotate
```

Running `notescli mcp` starts the server over standard input and output. The command line defaults to Advanced tools and allows writes. Use `--read-only` to disable writes. When you start the server directly, adding `--allow-native` to `--read-only` enables native read tools in the selected mode. `mcp install` rejects that combination.

`mcp install` defaults to all supported local clients. Use `--detected` for local apps found on this Mac. Only `--client tailscale` sets up remote access or accepts `--write-folders`.
