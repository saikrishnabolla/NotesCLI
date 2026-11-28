# Notes CLI

Building the best Apple Notes CLI in the world.

Do most of what you’d normally do in Apple Notes from Terminal or with your AI agent. Search across your notes, open and edit them, import Markdown files, and export notes as Markdown with their attachments.

## Get started

On macOS 14 or later:

```sh
brew install saikrishnabolla/notescli/notescli
notescli onboard
notescli list --limit 5
```

`notescli onboard` walks you through granting Full Disk Access. Without Full Disk Access, you can still list, search, and read plain note text through Notes Automation. See the [install guide](docs/install.md) for details.

## Give it a Markdown file

Say you’ve written a research brief in `report.md`. Preview what’ll go into Notes, then run the same command without `--dry-run` to save it.

```sh
notescli report create --title "Weekly research" --file report.md --dry-run
notescli report create --title "Weekly research" --file report.md
```

Tables and checklists are still editable in Apple Notes. The [sample report](docs/examples/research-report.md) shows what you can do with images, links, and diagrams, too.

Going the other way? Export your notes as Markdown:

```sh
notescli export --out notes-export
```

Rich writes use a private Apple framework that can change with macOS updates. Keep a backup and run `notescli engine doctor` after updating.

## Common commands

Run `notescli` in Terminal to see the command menu and your five most recently edited notes. If you're calling it from a script or an agent, pass `--json` to get structured output.

```sh
notescli accounts --json
notescli folders --tree
notescli list --limit 20 --json
notescli search "project plan" --json
notescli show '#8800' --format markdown
notescli recent 10 --json
notescli pinned --limit 20
notescli capabilities --json
notescli add "Meeting notes" --body "# Notes"
notescli append NOTE_ID --body "Follow up Friday"
notescli diagram add NOTE_ID --file system-flow.html
notescli checklist add NOTE_ID "Follow up Friday"
notescli export --out notes-export --attachments
notescli delete NOTE_ID --yes
```

See [Commands](docs/commands.md) for the full command list.

## More

- Want slash commands and a formatting toolbar inside Apple Notes? Run `notescli editor --help`.
- Want an AI client to work with your notes? See [MCP setup](docs/mcp.md). You can start in read-only mode.
- Looking for a specific feature? See [what Apple Notes features are supported](docs/APPLE-NOTES-FEATURES.md).

[MIT License](LICENSE)
