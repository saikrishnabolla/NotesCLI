#!/usr/bin/env python3
"""Exercise the comparison with two synthetic executables. Never open Apple Notes."""

from contextlib import closing
import gzip
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import compare
import compare_isolated as isolated


MOCK = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

exe = Path(__file__)
ctl = exe.name == 'mock ctl'
args = sys.argv[1:]
op = args[0]
log = exe.with_name('calls')
before = log.read_text() if log.exists() else ''
with log.open('a') as f:
    print(json.dumps([exe.name, *args]), file=f)
print('WITHHELD', file=sys.stderr)
if op == '--version':
    print('notesctl 1.0.1' if ctl else '1.1.17')
    sys.exit(0)
assert '--json' in args and (ctl or '--read-only' in args)
mode = os.getenv('MOCK_MODE')
if mode == 'failure':
    print('WITHHELD')
    sys.exit(4)
if mode == 'malformed':
    print('WITHHELD')
    sys.exit(0)

locked = '11111111-1111-4111-8111-111111111111'
unlocked = 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA'
def row(uid):
    result = {'identifier':uid.lower()} if ctl else {'id':{'uuid':uid}}
    return dict(result, isLocked=uid == locked, title='WITHHELD')

if op == 'benchmark':
    assert not ctl and args[args.index('--backend')+1] == 'fake'
    data = dict(notes=int(args[args.index('--count')+1]), startup_ms=1, snapshot_ms=2,
                list_ms=3, index_ms=4, unchanged_index_ms=5, search_ms=6, path='WITHHELD')
    if mode != 'legacy':
        data.update(direct_list_ms=7, direct_show_ms=8)
elif op == ('notes' if ctl else 'list'):
    rows = [row(locked), row(unlocked)]
    if mode == 'locked' or (mode == 'drift' and '"list"' in before):
        rows.pop()
    data = rows if ctl else dict(notes=rows, nextCursor='WITHHELD')
    if mode == 'limited':
        data = dict(fidelity='limited', result=data)
elif op == 'show':
    assert args[1] == unlocked
    data = dict(row(unlocked), body='WITHHELD') if ctl else dict(summary=row(unlocked), document={'text':'WITHHELD'})
elif op == 'search':
    matched = args[1] == 'sample query'
    if ctl:
        assert '--report' in args
        cap = int(args[args.index('--scan-limit')+1])
        count = int(matched)
        scanned = min(8000,cap)
        cov = dict(candidateNotes=8000, scannedNotes=scanned, unexaminedNotes=8000-scanned,
                   returnedNotes=count, scanLimit=cap, resultLimit=int(args[args.index('--limit')+1]),
                   scanComplete=scanned==8000, stopReason='complete' if scanned==8000 else 'scan_limit',
                   bodyUnavailableNotes=3, extra='WITHHELD')
        if mode == 'bad_counts':
            cov['returnedNotes'] = 'WITHHELD'
        data = dict(status='ok', notes=[row(unlocked)] * count, coverage=cov, warnings=['WITHHELD'])
    elif '--index' in args:
        data = dict(hits=[{'noteID':unlocked}] if matched else [], coverage=dict(indexedNotes=8000,
                    matchingNotes=int(matched), lockedBodies=2, unavailableBodies=1, usedTypoFallback=not matched))
    else:
        data = dict(notes=[row(unlocked),row(locked)] if matched else [])
else:
    raise AssertionError('unexpected command')
print(json.dumps(data))
'''


class ComparisonTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "python3").symlink_to(sys.executable)
        self.log = root / "calls"
        self.cli, self.ctl = root / "mock cli", root / "mock ctl"
        for executable in (self.cli, self.ctl):
            executable.write_text(MOCK)
            executable.chmod(0o700)

    def invoke(self, *args, mode="", success=True):
        env = dict(os.environ, PATH=str(self.cli.parent), MOCK_MODE=mode, NOTESCLI_BACKEND="default",
                   NOTESCTL_STORE_DIR="", NOTESCTL_STORE_PATH="")
        p = subprocess.run([sys.executable, "-B", compare.__file__, "--notescli", self.cli,
                            "--runs", "1", *args], capture_output=True, text=True, env=env, timeout=30)
        for marker in ("WITHHELD", "sample query", "AAAA-", "aaaa-", "1111-", str(self.cli)):
            self.assertNotIn(marker, p.stdout + p.stderr)
        if success:
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(p.stderr, "")
            return json.loads(p.stdout)
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, "")
        return p.stderr

    def pair(self, *args, **kwargs):
        return self.invoke("--live", "--notesctl", self.ctl, "--query", "sample query", *args, **kwargs)

    def test_no_launch_without_explicit_opt_in_and_safe_arguments(self):
        for args in [(), ("--li",), ("--synthetic", "--indexed"), ("--live", "--synthetic"),
                     ("--live", "--query=--forget"), ("--live", "--scan-limit", "10001"),
                     ("--live", "--notesctl", self.cli), ("--live", "--notesctl", self.ctl.with_name("missing"))]:
            self.invoke(*args, success=False)
        self.assertFalse(self.log.exists())

    def test_mock_pair_rotates_runs_and_uses_matching_queries(self):
        result = self.pair("--show", "--indexed", "--query", "other", "--limit", "2")
        self.assertEqual(result["list"]["notescli"]["shared_with_notesctl"], 2)
        self.assertEqual(result["show"]["notesctl"]["returned"], 1)
        found, missing = result["search"]
        self.assertEqual(found["notescli_plain"]["returned"], 2)
        self.assertEqual(found["notescli_plain"]["shared_with_notesctl"], 1)
        self.assertEqual(found["notesctl"]["coverage"]["scannedNotes"], 5000)
        self.assertEqual(found["notesctl"]["coverage"]["stopReason"], "scan_limit")
        self.assertEqual(missing["notesctl"]["returned"], 0)
        self.assertTrue(missing["notescli_indexed"]["coverage"]["usedTypoFallback"])
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertEqual([c[1] for c in calls[4:8]], ["list", "notes", "notes", "list"])
        self.assertEqual([c[2] for c in calls if c[1] == "search"], ["sample query"] * 6 + ["other"] * 6)
        self.assertGreater(found["notesctl"]["median_ms"], 0)

    def test_optional_reads_and_maximum_cap(self):
        result = self.pair("--scan-limit", "10000")
        self.assertNotIn("show", result)
        self.assertNotIn("notescli_indexed", result["search"][0])
        self.assertTrue(result["search"][0]["notesctl"]["coverage"]["scanComplete"])
        self.assertIn("skipped", self.pair("--show", mode="locked")["show"])

    def test_result_limit_reports_partial_scan(self):
        data = dict(candidateNotes=10000, scannedNotes=14, unexaminedNotes=9986, returnedNotes=5,
                    scanLimit=5000, resultLimit=5, scanComplete=False, stopReason="result_limit",
                    bodyUnavailableNotes=1)
        args = SimpleNamespace(limit=5, scan_limit=5000)
        self.assertEqual(compare.coverage(data, True, 5, args), data)
        with self.assertRaises(compare.Failure):
            compare.coverage(data, True, 4, args)

    def test_rejects_unstable_malformed_or_failed_reads_without_leaking_output(self):
        for mode in ("drift", "limited", "failure", "malformed", "bad_counts"):
            self.log.unlink(missing_ok=True)
            self.pair(mode=mode, success=False)

    def test_synthetic_legacy_and_new_metrics(self):
        for mode in ("legacy", "current"):
            result = self.invoke("--synthetic", "--count", "100", mode=mode)
            self.assertEqual(result["mode"], "synthetic_notescli_only")
            self.assertEqual(result["version"], "1.1.17")
            self.assertEqual(result["internal"]["search"]["median_ms"], 6)
            self.assertEqual("direct_show" in result["internal"], mode == "current")
            self.assertEqual("direct_list" in result["internal"], mode == "current")

    def test_timing_excludes_first_run_and_uses_nearest_rank(self):
        self.assertEqual(compare.timing([1000, *range(20, 0, -1)]), {"first_ms": 1000, "median_ms": 10.5, "p95_ms": 19})
        with patch("compare.subprocess.run", side_effect=subprocess.TimeoutExpired("WITHHELD", 1)):
            with self.assertRaisesRegex(compare.Failure, "^process timed out$"):
                compare.invoke(["WITHHELD"], 1)


class IsolatedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def test_fixture_has_known_body_only_matches_and_read_only_permissions(self):
        db = self.root / "home" / isolated.STORE
        isolated.fixture(db, 32)
        self.assertEqual(db.stat().st_mode & 0o777, 0o400)
        with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as conn:
            rows = conn.execute("""SELECT ZIDENTIFIER, ZTITLE1, ZDATA FROM ZICCLOUDSYNCINGOBJECT
                                   JOIN ZICNOTEDATA d ON d.Z_PK=ZNOTEDATA WHERE Z_ENT=12
                                   ORDER BY ZMODIFICATIONDATE1 DESC""").fetchall()
        self.assertEqual([r[0] for r in rows], [isolated.note_id(i) for i in range(32, 0, -1)])
        self.assertFalse(any(q in title for _, title, _ in rows for q in isolated.QUERIES))
        bodies = [gzip.decompress(blob)[6:].decode() for _, _, blob in rows]
        self.assertEqual([i for i, text in enumerate(bodies) if "coffee" in text], [0, 10, 20, 30])
        self.assertEqual([i for i, text in enumerate(bodies) if "marigold" in text], [31])
        self.assertFalse(any("qzxbenchmarkmiss" in text for text in bodies))

    def test_rejects_changed_or_linked_source_before_compilation(self):
        source = self.root / "checkout"
        (source / "bin").mkdir(parents=True)
        (source / "notesctl").mkdir()
        (source / "bin/notesctl").write_text("raise SystemExit(1)")
        for name in isolated.MODULES:
            (source / "notesctl" / (name + ".py")).touch()
        with patch.object(isolated.py_compile, "compile") as compile_file:
            with self.assertRaisesRegex(compare.Failure, "differs from reviewed commit"):
                isolated.stage_source(source, self.root / "staging")
            module = source / "notesctl/cli.py"
            module.unlink()
            module.symlink_to(source / "bin/notesctl")
            with self.assertRaisesRegex(compare.Failure, "linked"):
                isolated.stage_source(source, self.root / "other")
            compile_file.assert_not_called()

    def sandbox(self, root, indexed):
        prefix = "/opt/homebrew/Cellar/python@3.13/3.13.1/Frameworks/Python.framework/Versions/3.13"
        with patch.object(sys, "base_prefix", prefix), patch.object(sys, "executable", prefix + "/bin/python3.13"):
            return isolated.sandbox(root, root / "notescli", root / "source/bin/notesctl", indexed, 3)

    def test_sandbox_failure_never_retries_outside_sandbox(self):
        with patch.object(compare, "invoke", side_effect=compare.Failure("failed")) as invoke:
            with self.assertRaisesRegex(compare.Failure, "preflight failed"):
                self.sandbox(self.root, False)
        invoke.assert_called_once()
        self.assertEqual(invoke.call_args.args[0][0], isolated.SANDBOX)

    def test_both_tools_always_use_private_home_and_sandbox(self):
        with patch.dict(os.environ, NOTESCLI_BACKEND="fake", NOTESCTL_STORE_DIR="WITHHELD", PYTHONPATH="WITHHELD"), \
                patch.object(compare, "invoke", return_value=(1, b"isolated\n")) as invoke:
            run = self.sandbox(self.root, True)
            run(["notescli", "list", "--read-only"], 3)
            run(["notesctl", "notes"], 3)
        self.assertEqual(invoke.call_count, 3)
        for call in invoke.call_args_list:
            argv, env = call.args[0], call.kwargs["env"]
            self.assertEqual(argv[0], isolated.SANDBOX)
            self.assertIn("(deny default", argv[argv.index("-p") + 1])
            self.assertEqual(env["HOME"], str(self.root / "home"))
            self.assertEqual(env["CFFIXED_USER_HOME"], env["HOME"])
            self.assertEqual(env["NOTESCTL_STORE_PATH"], str(self.root / "home" / isolated.STORE))
            self.assertEqual(env["SQLITE_TMPDIR"], str(self.root / "tmp"))
            self.assertEqual(env["NOTESCTL_CAPABILITY_HOST"], "direct")
            self.assertEqual(env["NOTESCLI_CAPABILITY_HOST"], "direct")
            self.assertTrue({"NOTESCTL_STORE_DIR", "NOTESCLI_BACKEND", "PYTHONPATH"}.isdisjoint(env))
            self.assertEqual(call.kwargs["cwd"], self.root / "tmp")
        cli = invoke.call_args_list[1].args[0]
        self.assertIn(isolated.CACHE, cli[cli.index("-p") + 1])
        ctl = invoke.call_args.args[0]
        self.assertIn(isolated.SCRATCH, ctl[ctl.index("-p") + 1])
        self.assertNotIn(isolated.CACHE, ctl[ctl.index("-p") + 1])
        self.assertEqual(ctl[-5:-2], ["-I", "-S", "-B"])

    def test_rejects_private_copy_left_after_process_exit(self):
        with patch.object(compare, "invoke", return_value=(1, b"isolated\n")):
            run = self.sandbox(self.root, False)
            directory = self.root / "tmp/notescli-snapshots-test/copy"
            directory.mkdir(parents=True)
            (directory / "NoteStore.sqlite").touch()
            with self.assertRaisesRegex(compare.Failure, "private database copy"):
                run(["notescli", "list"], 3)

    def test_verifies_old_index_output_and_detects_wrong_ids_and_body(self):
        args = SimpleNamespace(count=32, limit=2, scan_limit=20)
        argv = ["notescli", "search", "marigold", "--index"]
        name = "notescli_indexed"
        for number in (1, 2):
            output = json.dumps({"hits": [{"noteID": isolated.note_id(number)}]})
            result = compare.decode(name, argv, output, args)
            self.assertIsNone(result[0]["coverage"])
            if number == 1:
                isolated.verify(args, name, argv, output, result)
            else:
                with self.assertRaises(compare.Failure):
                    isolated.verify(args, name, argv, output, result)
        with self.assertRaises(compare.Failure):
            isolated.verify(args, "notesctl", ["notesctl", "show", isolated.note_id(32)],
                            '{"body":"wrong note"}', ({}, (), ()))


if __name__ == "__main__":
    unittest.main()
