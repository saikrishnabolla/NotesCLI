#!/bin/bash -p
set -euo pipefail
umask 077

BINARY="${1:-$(/usr/bin/dirname "$0")/../.build/debug/notescli}"
[[ -f "$BINARY" && -x "$BINARY" ]] || { echo "Build notescli first: swift build" >&2; exit 1; }

# Ignore the caller's temporary directory, client paths and Notes CLI overrides.
TEST_HOME="$(/usr/bin/env -i /usr/bin/mktemp -d -t notescli-home)"
trap '/bin/rm -rf -- "$TEST_HOME"' EXIT

/usr/bin/env -i HOME="$TEST_HOME" CFFIXED_USER_HOME="$TEST_HOME" TMPDIR="$TEST_HOME/" \
    PATH="" NOTESCLI_CAPABILITY_HOST=direct /usr/bin/python3 -I -B -S - "$BINARY" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

binary = Path(sys.argv[1]).resolve(strict=True)
# Foundation can drop /private from a path that macOS exposes through /var
# or /tmp. Accept that spelling only when it resolves to this exact binary.
commands = {str(binary)}
if binary.parts[:2] == ("/", "private"):
    alias = Path("/", *binary.parts[2:])
    if alias.is_file() and alias.resolve(strict=True) == binary:
        commands.add(str(alias))
home = Path(os.environ["HOME"])
# An unscoped command can invoke Claude Code or contact Tailscale.
clients = {
    "codex": (".codex/config.toml", None),
    "cursor": (".cursor/mcp.json", "mcpServers"),
    "claude-desktop": ("Library/Application Support/Claude/claude_desktop_config.json", "mcpServers"),
    "vscode": ("Library/Application Support/Code/User/mcp.json", "servers"),
}

def mcp(client, action, *flags):
    return subprocess.check_output(
        [binary, "mcp", action, "--client", client, *flags], cwd=home, stdin=subprocess.DEVNULL
    )

for client, (relative_path, key) in clients.items():
    path = home / relative_path
    path.parent.mkdir(parents=True, exist_ok=True)
    if key is None:
        original = '[theme]\nname = "dark"\n[mcp_servers.keep]\ncommand = "keep"\n'
        path.write_text(original)
    else:
        original = {"theme": "dark", key: {"keep": {"command": "keep"}}}
        path.write_text(json.dumps(original))

    for mode in ("advanced", "standard", "essential"):
        flags = ["--read-only"]
        if mode != "advanced":  # Check the default as well as explicit modes.
            flags.extend(["--mode", mode])
        mcp(client, "install", *flags)
        installed = path.read_bytes()
        if key is None:
            expected = {
                original + '[mcp_servers.notescli]\n'
                + f'command = {json.dumps(command, ensure_ascii=False)}\n'
                + f'args = {json.dumps(["mcp", *flags])}\n'
                for command in commands
            }
            assert installed.decode() in expected, (client, mode)
        else:
            data = json.loads(installed)
            entry = data[key].pop("notescli")
            assert data == original, (client, mode)
            assert entry["command"] in commands, (client, entry)
            assert entry["args"] == ["mcp", *flags], (client, entry)

        backups = set(path.parent.glob(path.name + ".backup-*"))
        mcp(client, "install", *flags)
        assert path.read_bytes() == installed, f"Reinstall changed {client} settings"
        assert set(path.parent.glob(path.name + ".backup-*")) == backups, f"Reinstall changed {client} backups"

        report, = json.loads(mcp(client, "status", "--json"))
        assert report["client"] == client and report["connected"] is True, report
        assert report["read_only"] is True and report["mode"] == mode, report

    mcp(client, "uninstall")
    restored = path.read_text() if key is None else json.loads(path.read_bytes())
    assert restored == original, f"Uninstall did not restore {client} settings"
PY

echo "MCP config tests passed in an isolated HOME."
