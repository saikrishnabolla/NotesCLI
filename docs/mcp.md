# Connect an AI app to Notes CLI

The Model Context Protocol (MCP) lets an AI app search and read Apple Notes on this Mac. Start with read-only access. The connected app can see note content, so check how it handles your data before connecting it.

Open **Notes CLI** from Applications or run `notescli onboard --window`. Choose **Connected apps**, select an app and choose **Review Access**. Check what it can do before choosing **Connect**. To change a connection, choose **Change** beside the app. Use the minus button to disconnect it. Restart the app after a change.

You can also connect one from Terminal:

```bash
notescli mcp install --client codex --mode essential --read-only
notescli mcp status --client codex
```

Restart the app. Try “Which notes did I change in the last seven days?” or “Find the notes with unfinished checklists in my Work folder.”

![Select apps, tools and access in the setup window](images/Setup-apps.png)

## Choose tools and access

The setup window starts with **Essential** and **read only**. The `mcp` and `mcp install` commands keep their previous defaults: **Advanced** and **writes allowed**. Pass both `--mode` and `--read-only` on the command line when you want a smaller read-only set. `mcp status` reports the recorded mode and access.

| Mode | What it includes |
| --- | --- |
| Essential | Search, browse, read notes and view attachments. With writes enabled, create, edit, rename, move and undo. |
| Standard | Adds backlinks, tables, counts and history. With writes enabled, edit checklists and sections, manage tags, pin, delete and revert. |
| Advanced | Includes scans and drawings. With writes enabled, apps can also delete notes, manage folders and change the default account and other Notes settings. |

The server checks the selected mode and access permissions on every call. Connections through `Notes CLI.app` and Tailscale cannot read your clipboard, use your camera, run local diagnostics or choose arbitrary files on your Mac. This also applies when the app’s command runs without its background service.

If a client skips the Files extension, `tools/list` omits `attach_upload`. A client using MCP `2026-07-28` with write access can still call it to send [inline files](#long-requests-uploads-and-skills).

These counts come from `tools/list` tests. Each cell shows **basic / Apps / Apps with Files**. Apps enables the interactive workspace. Files lets the client advertise upload support. The counts assume the default native tool settings and an available native writer for connections that allow writes.

| Mode and connection | Read only | Writes allowed |
| --- | ---: | ---: |
| Essential, all | 11 / 12 / 12 | 17 / 19 / 20 |
| Standard, all | 22 / 23 / 23 | 42 / 44 / 45 |
| Advanced, direct | 32 / 33 / 33 | 166 / 168 / 169 |
| Advanced, app or Tailscale | 30 / 31 / 31 | 146 / 148 / 149 |

## Interactive workspace

Clients that support MCP Apps can display the workspace alongside a tool result. Browse accounts, folders and tags, choose an activity date, or open a saved search. Use the search field for suggestions. Open a note to read Markdown, tables and checklists.

![Notes workspace in dark mode](images/notes-widget-dark.png)

Use **Share with chat** to review selected paragraphs or add a complete note by title. Choose **Send to chat** or **Add to context** if your client offers it. For notes too long to share in full, select the passages you need. An AI app may already receive content when it calls a read tool.

With edits enabled, choose **Review changes**, check the words added or removed, and confirm. You can edit a proposal and preview it again. The editor keeps single line breaks. For long edits, it checks the full draft and the original text before it offers confirmation. If the app has only a summary of the change, open the note and review the full draft in the editor.

Use **Move** or drag a note to a folder. Check the account and folder path before confirming. If someone renames, moves or deletes the destination, choose **Refresh folders** and review the move again.

<img src="images/notes-widget-proposal.png" width="640" alt="Review a proposed change before confirming it"> <img src="images/notes-widget-phone.png" width="220" alt="Narrow view of the fictional Notes workspace">

The workspace stays view-only if Notes Automation provides limited data or the app can't verify access. It blocks edits to shared, deleted and locked notes. Load all pages before editing text. You can't replace the full text of a note that has attachments in this view. If the note changes during review, reload it and review again.

### Try the workspace with fictional notes

From a checkout with Node.js, run:

```sh
mkdir -p .build
node scripts/widget-demo.mjs > .build/notes-workspace.html
open .build/notes-workspace.html
```

The offline demo uses a simulated client and fictional data. Append `?dark`, `?phone`, `?readonly`, `?proposal` or `?move` to the file URL to try other views. Reload to reset it.

To try the tools with a local client, start `notescli mcp --backend fake --mode essential --read-only`. The server uses two fictional notes. Omit `--read-only` to try edits in that session. Restarting resets the notes. The sample index, saved searches and edit history stay in `~/.notescli-fake`. File exports still write to the paths you choose. The sample server can't install client connections or start a remote service.

### Test the workspace offline

Both browser tests need Node.js and a Chromium-based browser. The scripts look for Google Chrome or Microsoft Edge in `/Applications`. For another installation, set `CHROMIUM` to the browser's executable path.

Run `node scripts/widget-test.mjs` to check the workspace with the simulated client. To test it with the Notes CLI server, build the debug executable and run the integration test from the repository root:

```sh
swift build --product notescli --force-resolved-versions
node scripts/widget-integration.mjs .build/debug/notescli
```

The integration test starts the real MCP server with `--backend fake` in a temporary home directory. It records responses for fictional notes, then replays them offline in the browser. The test checks edit previews, confirmation, saved searches and read-only access. It needs no live host or access to your Apple Notes.

## Tools

Use `tools/list` to see what this connection supports. Examples of read tools:

```text
list_accounts  list_folders  list_notes  search_notes  query_notes
history  diff
get_note  get_notes  list_tags  list_attachments  list_backlinks
get_deeplink  list_smart_folders  list_deleted  recent_notes  today_notes
pinned_notes  count_notes  get_stats  get_capabilities  get_raw_note
related_notes  get_write_policy  file_diff
index_status  get_attachment  anchor_list  anchor_resolve  table_get  recording_transcript
```

Scripting, export, and sync tools:

```text
save_attachment  export_notes  file_pull  file_push  sync_notes  anchor_add
anchor_prune
create_note  append_to_note  prepend_to_note  update_note
insert_under_heading  replace_section  replace_text  rename_note
move_note  delete_note  batch_move_notes  batch_delete_notes
create_folder  rename_folder  delete_folder  write_markdown
```

`export_notes` accepts `markdown`, `html`, `json`, `ndjson`, `sqlite`, `zip`, `pdf`, `docx`, `rtf`, `epub`, `bear`, `joplin`, and `quiver`. It also accepts `combine`, `scans_pdf`, and `order` (`display`, `modified`, `created`, or `title`).

`sync_notes` and `file_push` run only on a direct local connection. The terminal or app running the server needs [full Notes access](install.md#finish-setup) to check attachments and sharing, even for previews.

**Folder sync.** Call `sync_notes` with `directory`, `folder` and `dry_run: true`. Use a folder ID if names repeat. Keep `.notescli-sync.json` in the directory. By default, sync restores a missing copy. Set `propagate_deletes: true` in both calls only if the user wants to delete the remaining copy. This can remove local files from disk.

Check `report.actions` and `report.conflicts`. If the preview says `truncated: true`, it shows only some of `total_actions`. Review the full plan with `notescli sync <directory> --folder <folder> --engine scripting --dry-run --json`. Add `--propagate-deletes` if you set `propagate_deletes: true`.

After approval, repeat the call without `dry_run`. The server checks both copies again and backs up readable notes in the selected folder and its subfolders in that account. It can export shared notes but won't edit or delete them.

After sync, check `result.outcome`, `journalID` and the full conflict count in `details.conflicts`. For large results, the server shortens only `details.actions` and includes `truncated: true` and `total_actions` at the top level.

**Single-file sync.** Start with `file_pull` and a new Markdown path. Keep the `notes-id` header and the `.notescli` folder beside the file. Use the file itself. These tools reject symbolic links and duplicate note IDs in the header. `file_diff` compares both copies with their last shared version without changing them.

`file_pull` and `file_push` accept `dry_run`. Check `report.action` in the `file_push` preview. Pass its `revision` as `expect_revision` and `file_sha256` as `expect_file_sha256` to detect changes since the preview. Avoid saving the file in another editor during either operation. A save between the final check and file replacement could be lost.

After a push, read `result.outcome`, `result.message` and, when present, `details.action`. Even a `verified` result can leave a conflict or a newer local edit to resolve.

If the action is `pending`, a previous push may have succeeded. Follow the message before retrying. If the previous write is uncertain or the history can't support a safe merge, pull to a **new file** and compare both copies. Pushing a file with `notes-id` and no history can replace newer text in Notes. See [Recovery and sync](commands.md#recovery-and-sync).

For both `sync_notes` and `file_push`, a replay (`replayed: true`) or an `unknown` outcome can omit `details`. Check the journal and both copies before deciding what to do. Never repeat a write just to get missing details.

Examples of native tools on write-enabled servers:

```text
create_report  checklist_list  checklist_add  checklist_toggle  checklist_check_all
checklist_uncheck_all  checklist_clear_done  pin_note  unpin_note
tag_add  tag_remove  tag_rename  tag_delete  link_add  link_list
collaboration_activity
attach_pasteboard  add_url  link_capture  undo  revert
smart_folder_create  smart_folder_rename  smart_folder_delete
text_find  text_insert  text_delete  text_replace
format_paragraph  format_inline  attach_file  diagram_add  delete_attachment
drawing_add  drawing_create  drawing_export
table_create  table_set  table_add_row  table_add_column
table_remove_row  table_remove_column  duplicate_note  restore_note  move_folder
recording_add  recording_create  recording_transcribe  recording_summary_clear
get_notes_settings  set_auto_convert_tags  evaluate_math  insert_math_result
get_note_container_view  set_query_date_grouping  set_auto_format_markdown
set_dark_backgrounds  set_show_note_count
```

`move_folder` moves the folder named by `ref`. Set `account` to a name or ID to look up both `ref` and `parent` in that account. Omit `parent` to move the folder to the account root.

For `create_report` on a direct local connection, supply either `body` or a Markdown `file`. The optional `attachments` list accepts local paths or HTTPS URLs. Through `Notes CLI.app` or Tailscale, send `body` without local files and omit `attachments`. See [report creation and replacement](commands.md#command-reference).

The recording write tools accept `transcript_path` for timed transcript JSON produced by `notescli recording transcribe-file`. Use it instead of `transcribe`.

The server also provides `notes://folders`, the `notes://note/{uuid}` resource template, and the `find_note` and `weekly_review` prompts. Note references accept `#123`, UUIDs, Core Data IDs, short IDs such as `n123`, bare numeric IDs such as `123`, and exact titles. If `#123` or `123` matches one note by number and another by title, the tool returns `ambiguous_reference` with both candidates. Use `id:123` to match only the number or ID and `title:#123` to match only the exact title.

`list_notes`, `search_notes` and `query_notes` return `next_cursor` when there are more results. Pass it back as `cursor` with the same filters and sort. `query_notes` uses the [indexed search language](commands.md#search) and returns coverage counts. Set `group_by` to `folder`, `tag` or `kind` for counts across pages.

`get_note` returns `revision` and at most 16,000 bytes of text per page. `get_notes` includes a revision for each note. Use `next_offset` from a note as the next `offset` for `get_note`; it counts whole characters. Check that the revision stays the same across pages. Reduce the page size if a result exceeds the 48 KB response budget. A `page_too_small` error means you need a larger limit to fit the next character.

An Apps client can call `workspace_overview` for accounts, folders, tags, saved searches and the last year's activity. Follow `next_offset` to load more. With writes enabled, `save_search` accepts `name` and `query`, or `name` and `remove: true`. Searches are local to this Mac.

`get_note` accepts `format=outline` and returns a heading tree with UTF-16 offsets. `list_notes` and `search_notes` accept `has` with `image`, `audio`, `pdf`, `scan`, `drawing`, `table`, `checklist`, `link`, or `file`. `list_accounts` includes `default_location`.

`get_attachment` returns JPEG previews up to 1,600 pixels on the longest side and includes audio inline when it fits. If the preview or audio doesn't fit, the tool returns a resource link. `table_get` returns decoded native tables as Markdown, JSON, or CSV. The anchor tools use `~/Library/Application Support/NotesCLI/anchors.sqlite`. `index_status` returns index details and background-job progress.

## Install client config

```bash
notescli mcp install --detected --mode essential --read-only
notescli mcp status
```

`--detected` limits setup to supported local apps found on this Mac. Use `--client all` to target every supported local client. To allow changes for one app, run its install command without `--read-only`:

```bash
notescli mcp install --client codex --mode standard
```

The installer records the absolute path of the running `notescli` command. Run it from the location you plan to keep. It preserves other servers, backs up configuration files before editing and skips an existing entry if it can't verify ownership or detects your edits. Check the printed status for skipped clients.

| Client | Config method |
| --- | --- |
| Claude Code | `claude mcp add --scope user` when the `claude` command exists |
| Claude Desktop | `~/Library/Application Support/Claude/claude_desktop_config.json` |
| Codex | `~/.codex/config.toml` under `[mcp_servers.notescli]` |
| Cursor | `~/.cursor/mcp.json` |
| VS Code | `~/Library/Application Support/Code/User/mcp.json` |

Restart desktop clients after changing their config. If `CLAUDE_CONFIG_DIR` points to a custom Claude Code profile, setup skips Claude Code and leaves both profiles alone. To connect the default profile, run setup from a shell where `CLAUDE_CONFIG_DIR` is unset.

## Tailscale endpoint

```bash
notescli mcp install --client tailscale --mode essential --read-only
notescli mcp install --client tailscale --mode standard --write-folders "Notes > Projects"
notescli mcp token show
notescli mcp token rotate
```

Choose one of the first two commands. The second allows writes in the specified folder tree. Both start a local background service and mount `/notescli` with `tailscale serve`. The installer keeps existing Serve routes. Requests need the bearer token printed by `mcp token show`. Keep this token private. `mcp token rotate` replaces it.

Reinstalling without `--write-folders` keeps the existing ceiling. Pass `--write-folders ""` to clear it.

## Long requests, uploads and skills

Notes CLI supports MCP through `2026-07-28`. Run `notescli mcp` for a local connection over standard input and output. Independent reads can run together. The server runs one write at a time.

- **Tasks:** Clients that declare the Tasks extension can receive a task ID after two seconds. Use `tasks/get` for the result. `tasks/cancel` can stop a read or queued write. Once a write starts, the server finishes checking and recording it. Cancellation alone doesn't tell you whether the note changed. A running server keeps completed tasks in memory for an hour. Restarting it clears them.
- **Files:** `attach_upload` takes a note `ref` and a `file` object with `id`, `name`, `mimeType` and `size` in bytes. Send up to 3,000,000 decoded bytes as base64 in `data`. An authenticated HTTP client with upload support can send up to 64 MiB using the returned `PUT` path. Start the upload within 10 minutes of the original request. Once the upload finishes, repeat the same call with `requestState` within 15 minutes of that original request. The server checks the note, revision, folder and file again. It records the filename, size and checksum in the journal, leaving out the uploaded bytes and temporary path.
- **Skills:** `skills/list` and `skills/get` describe the built-in guide at `skill://notescli/SKILL.md`. Use `resources/read` to read it. The guide covers search, reviewing edits and checking results.

## Remove client config

```bash
notescli mcp uninstall --client cursor
notescli mcp uninstall --client all
notescli uninstall --dry-run
notescli uninstall
```

Use `--dry-run` to review removal first. `mcp uninstall --client all` includes any recorded Tailscale connection. The full uninstaller also stops your background service and removes recorded files. It can keep a shared copy of the app. `--keep-config` retains onboarding and HTTP configuration. See [removal](install.md#remove-notes-cli).

## Use the plugins

The repository includes a Claude Code marketplace in `.claude-plugin/marketplace.json` and a Codex marketplace in `.agents/plugins/marketplace.json`. Both start the installed `notescli mcp` server and include the Notes CLI agent skill.

## Write safety

To review a change from an AI client:

1. Call `get_write_policy` and `get_note`. Keep the stable note ID and `revision`.
2. Preview the edit with `dry_run: true` and `expect_revision` set to that revision. Show the proposed change to the user.
3. After approval, repeat the call with the same `expect_revision` and without `dry_run`. For `move_note`, pass the preview's `arguments.folder` as `folder` and `arguments.expect_destination` as `expect_destination`. These identify the exact folder, account and path. On `stale_note` or `stale_folder`, reload the note or folders and review a fresh preview.

`update_note` and `append_to_note` accept `preserve_line_breaks: true` to keep single line breaks, as the workspace does. By default, Markdown treats a single line break within a paragraph as a space.

Only `append_to_note`, `update_note`, `prepend_to_note` and `write_markdown` can return the `preview` fields below. The call must include `body`. The note must be unlocked and the server must be able to decode it.

If the full preview fits within 48 KB, it includes `preview.before` and `preview.after`. For larger previews, the server omits `arguments.body` and returns two SHA-256 checksums. Use UTF-8 bytes for both checks:

- Compare `preview.before_sha256` with the checksum of the complete Markdown from `get_note`, including attachments.
- Compare `preview.body_sha256` with the checksum of the exact `body` you sent.

Keep the original draft for confirmation. Stop if either checksum differs or you don't have the full text.

Example arguments for `append_to_note` (substitute the values returned by `get_note`):

```json
{"ref":"id:NOTE_ID","body":"Follow up Friday","dry_run":true,"expect_revision":"REVISION"}
```

The workspace asks for confirmation. A client with write access can also call tools directly, so only grant it to apps you trust. Check `result.outcome` after a Notes write:

- `verified`: for `sync_notes` and `file_push`, the operation finished. Check for conflicts and skipped changes. For other writes, a fresh database read confirmed the change.
- `unverified`: Notes accepted the write, but the readback did not prove it.
- `unknown`: Notes CLI couldn't confirm what changed. Check the current state and never retry automatically.
- `rolled_back`: a native create failed after Notes saved the new note, so Notes CLI moved that note to Recently Deleted. Nothing was kept; `noteID` names the removed note. If the move fails, the outcome is `unknown` with the same `noteID`.

Use [fictional notes](#try-the-workspace-with-fictional-notes) for experiments. Test in a live library only with permission. Use a folder named `notescli-test` and titles beginning with `notescli-test-`. Deleting a note moves it to Recently Deleted.

`--write-folders` limits which folder trees a Tailscale connection can change. It leaves reads unrestricted. `write_folders` on a call can narrow that list. For moves, both folders must qualify. Read-only mode hides filesystem and Notes write tools. Index lookups may still refresh the local cache.

`history` and `diff` read the exact pre-write snapshots created by Notes CLI. Native `undo` and `revert` can recreate missing scans, recordings, drawings, rich links, maps, tables, table-cell inline objects, Paper documents, and generic files, then verify the restored topology and bytes.

Servers that allow writes enable native tools by default. Older configurations can keep `--allow-native`. Read-only servers hide native tools by default. Starting `notescli mcp --read-only --allow-native` directly exposes native read tools in the selected mode and keeps writes disabled. `notescli mcp install` rejects that flag combination.

Native write results include `engine` and `operationID` when available. Native writes use Notes' private framework and data store and can break after a macOS update.

The server uses native body writes by default. Start it with `--engine scripting` or set `NOTESCLI_ENGINE=scripting` to make body tools use scripting when they support it. Native-only tools still use native unless a tool call explicitly asks for `engine: "scripting"`, which returns an error.

`collaboration_activity` is read-only. It returns bounded raw activity data and hashes. It decodes a JSON tree only when Foundation accepts the stored bytes and does not assign meanings to unknown event formats.

`drawing_add` and `drawing_create` convert an SVG file to editable `com.apple.paper` strokes. They accept `ink`, `width`, `color`, `bw`, `size`, `fit`, and `fill`. `drawing_export` returns SVG text or a base64-encoded PNG and can select one attachment with `attachment_id`.

`diagram_add` accepts a note `ref`, an SVG or HTML `file`, `as` (`image` or `drawing`), `width`, `scale`, `background`, and `dark`. Image mode renders and inserts a PNG with embedded source. Drawing mode converts supported SVG shapes and paths to editable Paper strokes; outline SVG text first.

On a direct local connection, `create_note` accepts an `attachments` array in native mode. With native mode enabled, `update_note` and `write_markdown` preserve `notescli-attachment:ID` references. Note edits such as `append_to_note` accept `allow_shared`, `wait_sync` and `sync_timeout`. Shared writes require Notes write permission. A sync timeout returns `syncPending: true` without retrying the write.

## Troubleshoot

Run:

```bash
notescli doctor --json
notescli mcp status
notescli permissions
```

If a desktop client cannot start the server, reinstall its entry from the final installed binary. If reads fail, grant Full Disk Access to the app that hosts MCP. If writes fail, allow that app to automate Notes.
