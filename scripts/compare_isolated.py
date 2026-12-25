#!/usr/bin/env python3
"""Run both real commands on one temporary Notes database. No live mode or downloads."""

import argparse
from contextlib import closing
from functools import partial
import gzip
import hashlib
import json
import os
from pathlib import Path
import py_compile
import re
import shutil
import sqlite3
import sys
import tempfile

if __name__ == "__main__":
    if not (sys.flags.isolated and sys.flags.no_site):
        sys.exit("Run with python3 -I -S -B scripts/compare_isolated.py. See docs/comparison.md.")
    sys.path.append(str(Path(__file__).resolve().parent))

import compare


REVISION = "021ac7740c3628c0fe0da962a9edf33585d5d971"
# SHA-256 of the ordered path, NUL and binary SHA-256 of each reviewed file.
SOURCE_DIGEST = "08160b897387eedd8ef952e602250a22b3fb0a07c75fb0b0d5bbab6e726b5a4a"
MODULES = """__init__ attachment_policy bridge cli colors compose drawing_svg editing
host_capabilities input_io installed_runtime notes_proto output output_capabilities
paper private protobuf_text protocol_contract read_broker runtime sealed_runtime
search_query store svg_import template_codec template_schema url_policy word_count""".split()
QUERIES = ("coffee", "marigold", "qzxbenchmarkmiss")
STORE = Path("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
SANDBOX = "/usr/bin/sandbox-exec"


def stage_source(source, target):
    # Never import from the checkout. Exclude its caches, settings, native helpers
    # and optional MCP package. The upstream parser supports an absent MCP package.
    paths = ["bin/notesctl", *(f"notesctl/{name}.py" for name in MODULES)]
    digest = hashlib.sha256()
    for path in paths:
        item = source / path
        if item.parent.is_symlink() or item.is_symlink() or not item.is_file():
            raise compare.Failure("Missing or linked NotesCTL source file. Check the pinned checkout.")
        data = item.read_bytes()
        digest.update(path.encode() + b"\0" + hashlib.sha256(data).digest())
        dest = target / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
    if digest.hexdigest() != SOURCE_DIGEST:
        raise compare.Failure(f"NotesCTL source differs from reviewed commit {REVISION}.")
    # Match ordinary repeated launches without letting the timed process write a cache.
    for path in paths[1:]:
        py_compile.compile(str(target / path), doraise=True)
    return target / paths[0]


def note_id(number):
    return f"00000000-0000-4000-8000-{number:012d}"


def body(number, count):
    text = f"Synthetic entry {number:05d}"
    if (count - number) % 10 == 0:
        text += " coffee"
    if number == 1:
        text += " marigold"
    return text


def payload(text):
    # Notes protobuf fields 2 -> 3 -> 2. All three lengths fit in one byte.
    data = text.encode()
    for field in (2, 3, 2):
        if len(data) >= 128:
            raise ValueError("Fixture text too long")
        data = bytes([field * 8 + 2, len(data)]) + data
    return gzip.compress(data, mtime=0)


def fixture(path, count):
    path.parent.mkdir(parents=True)
    with closing(sqlite3.connect(path)) as db:
        db.executescript("""
            PRAGMA page_size=4096;
            PRAGMA temp_store=MEMORY;
            CREATE TABLE Z_PRIMARYKEY(Z_ENT INTEGER,Z_NAME TEXT,Z_SUPER INTEGER);
            INSERT INTO Z_PRIMARYKEY VALUES(12,'ICNote',NULL),(14,'ICAccount',NULL),(15,'ICFolder',NULL);
            CREATE TABLE Z_METADATA(Z_UUID TEXT);
            INSERT INTO Z_METADATA VALUES('00000000-0000-4000-8000-000000000000');
            CREATE TABLE ZICCLOUDSYNCINGOBJECT(
                Z_PK INTEGER PRIMARY KEY,Z_ENT INTEGER,ZIDENTIFIER TEXT,ZNAME TEXT,ZTITLE2 TEXT,
                ZTITLE1 TEXT,ZFOLDER INTEGER,ZACCOUNT7 INTEGER,ZNOTEDATA INTEGER,ZNOTE INTEGER,
                ZMODIFICATIONDATE1 REAL,ZCREATIONDATE3 REAL,ZISPASSWORDPROTECTED INTEGER DEFAULT 0);
            INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZNAME)
                VALUES(1,14,'synthetic-account','Local');
            INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZTITLE2,ZACCOUNT7)
                VALUES(2,15,'synthetic-folder','Benchmarks',1);
            CREATE TABLE ZICNOTEDATA(Z_PK INTEGER PRIMARY KEY,ZNOTE INTEGER,ZDATA BLOB);
        """)
        for i in range(1, count + 1):
            db.execute("""INSERT INTO ZICCLOUDSYNCINGOBJECT
                       (Z_PK,Z_ENT,ZIDENTIFIER,ZTITLE1,ZFOLDER,ZACCOUNT7,ZNOTEDATA,ZMODIFICATIONDATE1,ZCREATIONDATE3)
                       VALUES(?,12,?,?,2,1,?,?,?)""", (i + 2, note_id(i), f"Note {i:05d}", i, i, i))
            db.execute("INSERT INTO ZICNOTEDATA VALUES(?,?,?)", (i, i + 2, payload(body(i, count))))
        db.commit()
        # Preserve the original page layout. Compacting it can mask failures
        # when SQLite reads deferred note bodies after the first query.
        compare.require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)])
    path.chmod(0o400)


# No Mach lookups, Apple events, network (including local sockets) or fork.
# Parameters are data, never interpolated into the sandbox language.
PROFILE = r"""(version 1)
(deny default (with no-log))
(allow process-exec* (literal (param "PROGRAM")) (literal (param "LAUNCHER")))
(allow file-read* file-map-executable (literal (param "PROGRAM"))
  (subpath "/System/Library") (subpath "/usr/lib") (literal "/")
  (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom"))
(allow file-read* (subpath (param "ROOT")))
(allow sysctl-read)
(allow signal (target self))
"""
PYTHON = r"""
(allow file-read-metadata (literal "/opt") (literal "/usr") (literal (param "BREW"))
  (subpath (param "CELLAR")) (subpath (param "OPT")))
(allow file-read* file-map-executable (subpath (param "RUNTIME"))
  (regex #"^/(opt/homebrew|usr/local)/(Cellar|opt)/(openssl@[0-9]+|sqlite|xz|zstd|mpdecimal)/.*[.]dylib$"))
"""
SCRATCH = '(allow file-write* (subpath (param "TMP")))\n'
CACHE = '(allow file-write* (subpath (param "CACHE")))\n'

# Ask the sandbox about its rules without contacting services or probing live files.
PREFLIGHT = """
import ctypes as c, os, sqlite3
f = c.CDLL('/System/Library/Frameworks/Foundation.framework/Foundation')
get = f.CFStringGetCString
get.argtypes = [c.c_void_p, c.c_void_p, c.c_long, c.c_uint32]
for key, fn in [('HOME', f.NSHomeDirectory), ('TMPDIR', f.NSTemporaryDirectory)]:
    fn.restype = c.c_void_p
    buf = c.create_string_buffer(4096)
    if not get(fn(), buf, len(buf), 0x08000100) or os.path.normpath(buf.value.decode()) != os.path.normpath(os.environ[key]):
        raise SystemExit(2)
check = c.CDLL('/usr/lib/libsandbox.dylib').sandbox_check
check.argtypes = [c.c_int, c.c_char_p, c.c_int]
for op in (b'mach-lookup', b'appleevent-send', b'network-outbound', b'process-fork'):
    if check(os.getpid(), op, 0) != 1:
        raise SystemExit(3)
for service in (b'com.apple.tccd', b'com.apple.tccd.system', b'com.apple.cfprefsd.agent', b'com.apple.appleevents'):
    if check(os.getpid(), b'mach-lookup', 2, c.c_char_p(service)) != 1:
        raise SystemExit(3)
store = os.environ['NOTESCTL_STORE_PATH']
for op, path, denied in [(b'file-read-data', store, 0), (b'file-write-data', store, 1),
                         (b'file-read-data', '/Users/example/Library/Preferences/example.plist', 1),
                         (b'file-read-data', '/Users/example/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite', 1),
                         (b'file-read-data', '/System/Applications/Notes.app/Contents/MacOS/Notes', 1),
                         (b'file-read-data', '/usr/bin/osascript', 1)]:
    if check(os.getpid(), op, 1, c.c_char_p(path.encode())) != denied:
        raise SystemExit(4)
print('isolated')
"""


def environment(root):
    home = root / "home"
    return {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(root / "tmp") + "/",
            "SQLITE_TMPDIR": str(root / "tmp"),
            "TZ": "UTC", "LC_ALL": "C", "PATH": "", "NOTESCLI_CAPABILITY_HOST": "direct",
            "NOTESCTL_CAPABILITY_HOST": "direct", "NOTESCTL_STORE_PATH": str(home / STORE)}


def sandbox(root, cli, launcher, indexed, timeout):
    runtime = Path(sys.base_prefix).resolve()
    interpreter = Path(sys.executable).resolve()
    match = re.fullmatch(r"(/opt/homebrew|/usr/local)/Cellar/python(?:@3\.\d+)?/[\w.]+/"
                         r"Frameworks/Python\.framework/Versions/3\.\d+", str(runtime))
    if not match or runtime not in interpreter.parents:
        raise compare.Failure("This sandbox requires a Homebrew Python framework with its standard interpreter.")
    brew = Path(match[1])
    env = environment(root)
    scratch = root / "tmp"
    scratch.mkdir()
    cache = root / "home/Library/Caches/NotesCLI"
    if indexed:
        cache.mkdir(parents=True)
    writable = SCRATCH + (CACHE if indexed else "")
    # SQLite checks each component of the absolute path for symlinks. Permit
    # stat on those exact parent directories, without listing their contents.
    parents = {f"P{i}": p for i, p in enumerate(root.parents) if p != Path("/")}
    metadata = "(allow file-read-metadata " + " ".join(f'(literal (param "{k}"))' for k in parents) + ")\n"

    def command(program, profile, **params):
        values = dict(ROOT=root, PROGRAM=program, TMP=scratch, CACHE=cache, **parents, **params)
        flags = [arg for key, value in values.items() for arg in ("-D", f"{key}={value}")]
        return [SANDBOX, *flags, "-p", PROFILE + metadata + profile, program]

    def python(extra=""):
        return [*command(interpreter, PYTHON + extra, RUNTIME=runtime, BREW=brew, CELLAR=brew / "Cellar",
                         OPT=brew / "opt", LAUNCHER=runtime / "Resources/Python.app/Contents/MacOS/Python"),
                "-I", "-S", "-B"]

    # Test the union of the Python library and Swift scratch permissions first.
    try:
        _, output = compare.invoke([*python(writable), "-c", PREFLIGHT], timeout, cwd=scratch, env=env)
        compare.require(output.strip() == b"isolated")
    except compare.Failure as error:
        raise compare.Failure(f"Sandbox preflight failed ({error}). No tools launched.") from None
    # SQLite may spill a large read-only ORDER BY to a temporary file.
    commands = {"notescli": command(cli, writable, LAUNCHER=cli), "notesctl": [*python(SCRATCH), launcher]}

    def run(argv, timeout):
        measured = compare.invoke([*commands[argv[0]], *argv[1:]], timeout, cwd=scratch, env=env)
        if argv[0] == "notescli" and any(scratch.glob("notescli-*/**/NoteStore.sqlite*")):
            raise compare.Failure("NotesCLI left a private database copy behind on exit.")
        return measured

    return run


def verify(args, name, argv, output, result):
    metrics, ids, _ = result
    if argv[1] == "--version":
        compare.require(name != "notesctl" or metrics["version"] == "1.0.1")
        return
    if argv[1] == "show":
        data = json.loads(output)
        text = data["body"] if name == "notesctl" else data["document"]["text"]
        compare.require(argv[2] == note_id(args.count) and text == body(args.count, args.count))
        return
    numbers = range(args.count, 0, -1)
    if argv[1] != "search":
        compare.require(ids == tuple(map(note_id, numbers[:args.limit])))
        return
    if name == "notesctl":
        numbers = numbers[:args.scan_limit]
    matches = [n for n in numbers if argv[2] in body(n, args.count)]
    expected = tuple(map(note_id, matches[:args.limit]))
    if name == "notescli_indexed":
        coverage = metrics["coverage"]
        if coverage is not None:
            compare.require(coverage["indexedNotes"] == args.count and coverage["matchingNotes"] == len(matches)
                            and coverage["lockedBodies"] == 0 and coverage["unavailableBodies"] == 0)
        compare.require(len(ids) == len(expected) and set(ids).issubset(map(note_id, matches)))
    else:
        compare.require(ids == expected)
    if name == "notesctl":
        coverage = metrics["coverage"]
        scanned = args.count - matches[args.limit - 1] + 1 if len(matches) >= args.limit else len(numbers)
        compare.require(coverage["candidateNotes"] == args.count and coverage["scannedNotes"] == scanned
                        and coverage["bodyUnavailableNotes"] == 0)


def benchmark(args):
    if sys.platform != "darwin" or sys.version_info < (3, 13) or not os.access(SANDBOX, os.X_OK):
        raise compare.Failure("Requires macOS sandbox-exec and Python 3.13 or later.")
    base = Path(os.environ["TMPDIR"]).resolve(strict=True)
    if not re.fullmatch(r"/private/var/folders/[\w-]+/[\w-]+/T(?:/opencode)?", str(base)):
        raise compare.Failure("Use the standard macOS temporary directory.")
    if (base / "opencode").is_dir() and not (base / "opencode").is_symlink():
        base /= "opencode"
    with tempfile.TemporaryDirectory(dir=base, prefix="compare-notes-") as directory:
        root = Path(directory)
        launcher = stage_source(args.notesctl_source, root / "source")
        cli = root / "notescli"
        shutil.copyfile(args.notescli, cli)
        cli.chmod(0o500)
        db = root / "home" / STORE
        fixture(db, args.count)
        digest = hashlib.sha256(db.read_bytes()).digest()
        run = sandbox(root, cli, launcher, args.indexed, args.timeout)
        measure = partial(compare.measure, run=run, verify=partial(verify, args))
        results = compare.workloads(args, "notescli", "notesctl", measure)
        compare.require("skipped" not in results["show"] and hashlib.sha256(db.read_bytes()).digest() == digest)
        return {"mode": "synthetic_head_to_head", "notes": args.count, "notesctl_commit": REVISION,
                "notescli_sha256": hashlib.sha256(cli.read_bytes()).hexdigest(), "python": sys.version.split()[0],
                "queries": QUERIES, **results}


def options():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--notesctl-source", type=Path, required=True, help=f"Local viticci/notesctl tree at {REVISION}.")
    parser.add_argument("--notescli", type=Path, default=Path(__file__).resolve().parents[1] / ".build/release/notescli")
    parser.add_argument("--indexed", action="store_true", help="Also search a temporary NotesCLI index.")
    parser.add_argument("--count", type=int, default=1000)
    parser.add_argument("--runs", type=int, default=20)
    parser.add_argument("--limit", type=int, default=10)
    parser.add_argument("--scan-limit", type=int, default=5000)
    parser.add_argument("--timeout", type=int, default=120)
    parser.set_defaults(show=True, query=QUERIES)
    args = parser.parse_args()
    if not (1 <= args.count <= 50000 and 1 <= args.limit <= 10000 and 1 <= args.scan_limit <= 10000
            and args.runs >= 1 and 1 <= args.timeout <= 3600):
        parser.error("Invalid count, limit, scan limit, runs or timeout.")
    return args


if __name__ == "__main__":
    try:
        print(json.dumps(benchmark(options()), indent=2))
    except compare.Failure as error:
        sys.exit(str(error))
    except (OSError, ValueError, KeyError, sqlite3.Error, py_compile.PyCompileError):
        sys.exit("Cannot prepare the isolated benchmark. Check source, binary and temporary directory.")
    except KeyboardInterrupt:
        sys.exit("Interrupted.")
