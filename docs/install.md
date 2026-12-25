# Install Notes CLI

Notes CLI requires macOS 14 or later. Choose one install method. The disk image includes the app and a copy of the command. [Homebrew](#homebrew) makes the command available in Terminal by name.

The [latest release](https://github.com/saikrishnabolla/NotesCLI/releases/latest) includes a disk image, two archives and a file of checksums to verify your download.

## Mac installer

1. [Download the disk image](https://github.com/saikrishnabolla/NotesCLI/releases/download/v1.2.0/notescli-1.2.0-macos-universal.dmg) and open it. Drag **Notes CLI** onto the **Applications** folder in the same window.
2. Open **Applications** in Finder and double-click **Notes CLI**. You can eject the disk image now.
3. Try searching the sample notes for `lake`. When you’re ready to use your own notes, choose **Notes access** in the sidebar, then **Start Notes CLI**. Notes CLI runs in the background and starts when you log in. If macOS asks, allow Notes CLI under **General > Login Items & Extensions**.
4. [Grant Notes access](#finish-setup), then return to Notes CLI. You can close the window and reopen Notes CLI from Applications to resume.
5. Press Command-F, type a title or phrase and press Return. Select a result to open it in Apple Notes. With an empty search field, choose **Show Recent**. For folders and sorting, choose **Open Note Picker**.

![Drag Notes CLI onto the Applications folder in Finder](images/NotesCLI-disk.png)

![Notes CLI Setup in Applications](images/Setup-install.png)

**Connected apps** and **Editor** are optional. Use the sidebar to change them at any time. Press Control-Command-S to hide or show the sidebar and Command-L to switch between light and dark mode. **View > Use System Appearance** follows your Mac’s settings.

**Updating from a disk image:** Finish any work in progress. Check that you have a newer version before you choose **Replace** in Finder. Open Notes CLI from Applications again. If an older copy is still running in the background, log out of your Mac and back in, then reopen Notes CLI.

A disk image whose name ends in `local-preview.dmg` contains **Notes CLI Setup Preview**. It simulates installation, permissions, app connections, editor startup and removal. It leaves System Settings, Finder and your clipboard alone. Its Terminal examples use fictional notes. The image has no Apple notarization ticket and must stay local.

### Use the installed app from Terminal

Setup leaves your Terminal settings alone. Select **Terminal** in the sidebar, choose an example and click **Copy Command**, or run:

```sh
"/Applications/Notes CLI.app/Contents/Helpers/notescli" list --limit 5
```

If Terminal already looks for commands in `~/.local/bin` and you have no other `notescli` command, you can create a shortcut there:

```sh
ln -s "/Applications/Notes CLI.app/Contents/Helpers/notescli" "$HOME/.local/bin/notescli"
notescli --version
```

This shortcut follows updates when you replace the app in Applications. If you remove the app, remove the shortcut you created, too.

## Homebrew

```bash
brew install saikrishnabolla/notescli/notescli
notescli onboard
```

The formula lives in the [saikrishnabolla/homebrew-notescli](https://github.com/saikrishnabolla/homebrew-notescli) tap. It installs the notarized universal release binary and does not build Swift source.

If Homebrew blocks an untrusted formula, run `brew trust --formula saikrishnabolla/notescli/notescli` and retry the install.

After `brew upgrade notescli`, run `notescli onboard` to update Notes CLI.app and check access. The command opens Notes CLI Setup when there’s a step left to finish. Use `notescli onboard --window` to include app connections and removal.

## Release archive

Download the `.tar.gz` file and its `.sha256` file from the same release. Check the archive, then install `notescli` in `~/.local/bin`:

```bash
grep 'tar.gz$' notescli-1.2.0-macos-universal.sha256 | shasum -a 256 -c -
tar -xzf notescli-1.2.0-macos-universal.tar.gz
./notescli onboard
mkdir -p "$HOME/.local/bin"
install -m 755 notescli "$HOME/.local/bin/notescli"
export PATH="$HOME/.local/bin:$PATH"
```

The `export` line tells this shell where to find `notescli`. For new Terminal windows, add the same line to your shell's startup file (`~/.zshrc` for zsh).

## Source build

Install Xcode Command Line Tools, then run:

```bash
xcode-select --install
git clone https://github.com/saikrishnabolla/NotesCLI.git
cd NotesCLI
swift build -c release --force-resolved-versions
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/notescli "$HOME/.local/bin/notescli"
export PATH="$HOME/.local/bin:$PATH"
notescli doctor
```

To keep `notescli` on your `PATH` in new Terminal windows, add the `export` line to your shell's startup file (`~/.zshrc` for zsh).

A local source build is not notarized and does not include `Notes CLI.app`. Release archives include the signed and notarized app.

A local build can send some commands to a running copy of `Notes CLI.app` with the same version. The app checks the build's signature and may reject it. To run a command directly with your terminal's permissions, prefix it with `NOTESCLI_CAPABILITY_HOST=direct`. For example:

```sh
NOTESCLI_CAPABILITY_HOST=direct .build/release/notescli list --limit 5
```

## Test a checkout

Run `scripts/test.sh` with full Xcode installed. If the Mac uses the standalone Command Line Tools, this script selects `/Applications/Xcode.app` for the test run. To choose another Xcode, set `DEVELOPER_DIR` to its `Contents/Developer` directory.

Run `python3 -B scripts/test-installer.py -v` to check the app’s Finder and background launch settings and the preview’s arguments. The test uses a temporary app that prints the command arguments. It never runs setup or needs a signing certificate.

To run the checkout without installing it, use `.build/release/notescli`. For example:

```bash
.build/release/notescli list --backend fake --limit 5
.build/release/notescli benchmark --count 10000 --json
```

`benchmark` creates a temporary database of short synthetic notes. It measures a `--version` process launch, two separate reads from private database copies (`direct_list_ms` and `direct_show_ms`), loading a complete snapshot, listing five notes from that snapshot, building a search index, checking the unchanged index, and finding ten matches. It reports times in milliseconds and peak process memory in bytes. The memory figure includes fixture setup. Scans, images and longer notes can change these costs.

Run `scripts/benchmark.sh` to build the release version and save results for 1,000, 10,000 and 50,000 notes in `.build/benchmarks/`. Compare runs on the same machine. The automated build also saves these results on pushes to `main`. See [comparison tests](comparison.md) for repeated measurements.

To preview the setup screens without installing anything or changing permissions, use `.build/release/notescli onboard --window --backend fake`. You can also [try the offline workspace demo](mcp.md#try-the-workspace-with-fictional-notes) or [test the workspace with real server responses](mcp.md#test-the-workspace-offline) using fictional notes.

For repeated searches of your own library, use `notescli search "project" --index`. The first search builds a local copy of searchable text in `~/Library/Caches/NotesCLI/index.sqlite`. Later searches check the Notes database and its recent changes file before refreshing. Use `notescli index --status` to check progress or `notescli index --rebuild` to refresh all the text.

## Finish setup

Open **Notes CLI** in Applications. If you installed with Homebrew, `notescli onboard` also opens the permission steps. If **Copy Path** appears, choose it first. Then choose **Open Full Disk Access**. In **Privacy & Security > Full Disk Access**, click **+** and select `/Applications/Notes CLI.app` if it’s missing from the list.

- On macOS 27.3 or later, look for **Choose Folders**. Press Shift-Command-G, paste `~/Library/Group Containers/group.com.apple.notes` and select only that folder. The screenshot shows this setup path in preview mode.
- On earlier versions, turn on **Full Disk Access** for Notes CLI. This lets it read other protected files too. If the app is missing, expand **Can’t find Notes CLI in the list?** and drag the app icon into System Settings. The switch in the picture is only an example. If you prefer limited access, Notes Automation can still list, search and read plain text in Terminal. Results label missing fields and the interactive workspace stays view-only.

![Full Disk Access and the interactive example](images/Setup-full-disk.png)

![Preview of the folder access instructions](images/Setup-access.png)

`sync`, `sync-daemon` and `file` run directly in the terminal or app that starts them. For folder sync and `file push`, repeat the steps above for that terminal or app, even for previews. Access for `Notes CLI.app` doesn't carry over. Automation alone can't check attachments or sharing.

Follow any macOS prompt to quit and reopen. When you return from System Settings, setup checks whether Notes CLI can read the Notes database. You can also choose **Check Again** or run `notescli onboard` again. The plain command leaves app connections alone.

If Notes CLI doesn’t respond, choose **Open Login Items** and check that macOS lets Notes CLI run in the background. Choose **Try Again**. If the service is missing, choose **Repair Setup** to add it back. If setup can’t verify the installed app, leave permissions unchanged. Download a fresh copy, drag it to Applications and reopen it there.

### Connect an app

Open **Connected apps**. Select the apps you want to connect, then choose **Review Access**. New connections start with Essential tools and read-only access. Adding another app turns editing off for the selection. Apps may send note content to their providers. Choose **Connect** only after reviewing the permissions. Reopen each app for the changes to take effect.

Use **Change** to review one app’s permissions or the minus button to disconnect it. Reopen the app after disconnecting. Setup leaves custom settings alone. [Remote access](mcp.md) requires separate setup.

To stop Notes CLI from accessing Notes, disconnect the apps first. In **System Settings > Privacy & Security**, turn off Notes CLI under **Full Disk Access** and turn off its access to Notes under **Automation**. Automation alone can still allow some reads and changes. Opening a search result in Apple Notes also uses Automation.

![Choose local apps, tools and whether the apps may change notes](images/Setup-apps.png)

### Optional editor

The editor adds slash commands and a formatting toolbar to Apple Notes. Select **Editor** in the sidebar to try formatting a sample note. This leaves the editor off.

Terminal setup offers the editor after checking Notes access. Choose **Leave Off** to decline. You can revisit that choice from Applications or with `notescli onboard --window`.

Choose **Enable Editor** to start the editor now and at login. If your settings require Accessibility, the same window shows the next step. Allow **Notes CLI** under **Privacy & Security > Accessibility** and choose **Try Again**. Setup checks that the editor started.

![Optional editor setup in the installer preview](images/Setup-editor.png)

If the editor stopped, choose **Start Editor** to try again. You can also turn it off after revoking Notes access. To stop it and keep it from starting at login, choose **Editor > Turn Off Editor** or run:

```sh
"/Applications/Notes CLI.app/Contents/Helpers/notescli" editor --login disable
```

### Other permissions

Grant Automation, Camera or Speech Recognition only when you need a feature that uses it. `notescli permissions --only automation` requests just Notes Automation. macOS shows its own prompts for these permissions.

Check access:

```bash
notescli onboard --check-only --json
notescli doctor
```

## After a macOS update

Run `notescli doctor --native --json`. Notes CLI checks its declared private-framework, Core Data, and SQLite contracts against the current system. If a declared contract changed, writes that require it stop before opening the Notes store. Other native features can still work. Plain-text writes may use AppleScript; rich writes fail instead of losing formatting.

**Live write:** `notescli doctor --native --canary --json` creates a test note in your Apple Notes library. It creates the `NotesCLI Test hardening` folder if needed, checks the saved content in the Notes database, then deletes the test note. The folder remains.

## Remove Notes CLI

Choose **Help > Uninstall Notes CLI** to review what will change. You can remove the background service even while it’s waiting for approval. Or run:

```sh
notescli uninstall --dry-run
notescli uninstall
```

Removal stops your background service and removes the connections and files that Notes CLI recorded for your account. It leaves your Apple Notes in place. Check the list for custom settings and a shared app marked `kept_shared`. Use `--keep-config` to retain setup settings. If you installed with Homebrew, run `brew uninstall notescli` to remove the command after cleanup.

Use your usual Mac account and home folder. If you changed `HOME` or `CFFIXED_USER_HOME` in Terminal, open Notes CLI from Applications to remove it. macOS ties background services to your account even when you point Terminal at a different folder.

If **Check remaining connections** appears, remove Notes CLI from the listed apps’ settings and reopen them. Setup keeps entries you changed or that it can’t verify. If `CLAUDE_CONFIG_DIR` points to a custom Claude Code profile, check that profile and the default one. If removal stops partway through, choose **Review Again** to see what remains before retrying.

## Sign and notarize a local release

Maintainers need the Notes CLI team’s Developer ID Application certificate. Choose one way to let Xcode submit the signed files to Apple:

- For a profile saved with `xcrun notarytool store-credentials`, set `NOTESCLI_NOTARY_PROFILE` to the profile name.
- For an existing App Store Connect key, set `NOTESCLI_NOTARY_KEY_PATH` to the absolute path of its `.p8` file and `NOTESCLI_NOTARY_KEY_ID` to the key ID. For a team key, also set `NOTESCLI_NOTARY_ISSUER_ID` to the issuer ID. Leave it unset for an individual key. Keep the file outside the checkout and never paste its contents into a command.

With those settings in your shell, run:

```sh
NOTESCLI_SKIP_FORMULA_UPDATE=1 scripts/build-release.sh
```

This sends the signed app and disk image to Apple for notarization. The script attaches Apple’s approval tickets, checks the results and saves the release files in `dist/`. It leaves the Homebrew formula alone and publishes nothing. The disk image build uses Python 3 and pip to download two libraries into a temporary folder. It verifies their hashes against `packaging/macos/layout-requirements.txt` and uses them to save the Finder layout. Neither library ships in the app.

Before sharing the disk image, open it in Finder. Check that double-clicking the app on the disk explains how to install it. On a test Mac, drag Notes CLI to Applications and open it from there. Setup should appear. Eject the disk image, reopen the installed app and check that setup still works. Launching the executable directly in Terminal skips part of the Mac launch process.
