#!/usr/bin/env python3
"""Time NotesCLI and NotesCTL reads. See docs/comparison.md for the workloads."""

import argparse
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import time


class Failure(Exception):
    """Only fixed labels and public diagnostics may reach the terminal."""


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # argparse normally echoes unrecognized arguments, including queries.
        self.exit(2, "Choose --synthetic or --live with valid options. See --help.\n")


def options():
    parser = Parser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--live", action="store_true", help="Read this Mac's Notes library with both tools.")
    mode.add_argument("--synthetic", action="store_true", help="Run only NotesCLI's temporary fixture benchmark.")
    parser.add_argument("--notescli", default=str(Path(__file__).resolve().parents[1] / ".build/release/notescli"))
    parser.add_argument("--runs", type=int, default=20, help="Measured runs after one initial run (default: 20).")
    parser.add_argument("--timeout", type=int, default=120, help="Seconds per process (default: 120).")
    parser.add_argument("--count", type=int, help="Synthetic notes, 1 to 50000 (default: 1000).")
    live = parser.add_argument_group("live reads only")
    live.add_argument("--notesctl", help="Path to viticci/notesctl (default: notesctl on PATH).")
    live.add_argument("--limit", type=int, help="Page size for both tools (default: 10).")
    live.add_argument("--scan-limit", type=int, help="NotesCTL scan cap, 1 to 10000 (default: 5000).")
    live.add_argument("--query", action="append", help="Repeat for each non-sensitive text query.")
    live.add_argument("--show", action="store_true", help="Read one unlocked note common to both lists.")
    live.add_argument("--indexed", action="store_true",
                      help="Also let NotesCLI create or refresh its local search cache.")
    args = parser.parse_args()
    if args.runs < 1 or not 1 <= args.timeout <= 3600:
        raise Failure("Use at least one run and a timeout of 1 to 3600 seconds.")
    if args.synthetic:
        live_values = (args.notesctl, args.limit, args.scan_limit, args.query)
        if args.show or args.indexed or any(x is not None for x in live_values):
            raise Failure("Live read options cannot be used with --synthetic.")
        args.count = 1000 if args.count is None else args.count
        if not 1 <= args.count <= 50000:
            raise Failure("Use --count 1 to 50000.")
    else:
        if args.count is not None:
            raise Failure("--count is for --synthetic only.")
        args.limit = 10 if args.limit is None else args.limit
        args.scan_limit = 5000 if args.scan_limit is None else args.scan_limit
        if not 1 <= args.scan_limit <= 10000 or not 1 <= args.limit <= 10000:
            raise Failure("Use --limit and --scan-limit between 1 and 10000.")
        args.query = args.query or ["coffee", "qzxbenchmarkmiss"]
        for query in args.query:
            if not re.fullmatch(r"[^\W_]+(?: [^\W_]+)*", query) or set(query.upper().split()) & {"AND", "OR", "NOT"}:
                raise Failure("Use words or numbers separated by spaces, without search operators.")
    return args


def executable(path, name):
    resolved = shutil.which(os.path.expanduser(path))
    if not resolved:
        raise Failure(f"{name} executable missing. Set --{name} to a trusted executable.")
    return resolved


def timing(samples):
    # The first invocation may build an index. Keep it separate even for --runs 1.
    measured = sorted(samples[1:])
    return {"first_ms": round(samples[0], 4), "median_ms": round(statistics.median(measured), 4),
            "p95_ms": round(measured[math.ceil(0.95 * len(measured)) - 1], 4)}


def invoke(argv, timeout, *, cwd=None, env=None):
    start = time.perf_counter_ns()
    try:
        child = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=timeout, cwd=cwd, env=env)
    except subprocess.TimeoutExpired:
        raise Failure("process timed out") from None
    except OSError:
        raise Failure("could not start process") from None
    elapsed = (time.perf_counter_ns() - start) / 1_000_000
    if child.returncode:
        raise Failure(f"exit {child.returncode}; child output withheld")
    return elapsed, child.stdout


def require(condition):
    if not condition:
        raise Failure("unexpected output or inconsistent counts")


def coverage(data, ctl, count, args):
    # Never forward an entire report: it can contain warnings, sync data and notes.
    if ctl:
        fields = ("candidateNotes", "scannedNotes", "unexaminedNotes", "returnedNotes",
                  "scanLimit", "resultLimit", "bodyUnavailableNotes")
    else:
        fields = ("indexedNotes", "matchingNotes", "lockedBodies", "unavailableBodies")
    result = {key: data[key] for key in fields}
    require(all(type(v) is int and v >= 0 for v in result.values()))
    if ctl:
        scanned, total = data["scannedNotes"], data["candidateNotes"]
        require(data["scanLimit"] == args.scan_limit and data["resultLimit"] == args.limit)
        require(count == data["returnedNotes"] <= scanned <= args.scan_limit)
        require(data["unexaminedNotes"] == total - scanned and data["bodyUnavailableNotes"] <= scanned)
        reason = "complete" if scanned == total else "result_limit" if count == args.limit else "scan_limit"
        require(data["scanComplete"] is (scanned == total) and data["stopReason"] == reason)
        require(reason != "scan_limit" or scanned == args.scan_limit)
        result.update(scanComplete=scanned == total, stopReason=reason)
    else:
        require(count == min(args.limit, data["matchingNotes"]) and data["matchingNotes"] <= data["indexedNotes"])
        require(data["lockedBodies"] + data["unavailableBodies"] <= data["indexedNotes"])
        require(type(data["usedTypoFallback"]) is bool)
        result["usedTypoFallback"] = data["usedTypoFallback"]
    return result


def decode(name, argv, output, args):
    """Return public metrics plus private IDs for consistency checks and show selection."""
    ctl = name == "notesctl"
    command = argv[1]
    if command == "--version":
        pattern = rb"notesctl (\d+\.\d+\.\d+)" if ctl else rb"(\d+\.\d+\.\d+)"
        match = re.fullmatch(pattern, output.strip())
        require(match)
        return {"version": match[1].decode("ascii")}, (), ()
    data = json.loads(output)
    if not ctl and data.get("fidelity") == "limited":
        raise Failure("NotesCLI has limited Automation access; full library reads required")
    if command == "show":
        row = data if ctl else data["summary"]
        identifier = row["identifier"] if ctl else row["id"]["uuid"]
        require(identifier.lower() == argv[2].lower() and row.get("isLocked") is False)
        require(isinstance(data["body"] if ctl else data["document"]["text"], str))
        return {"returned": 1}, (), ()
    indexed = name == "notescli_indexed"
    rows = data if command == "notes" else data["hits" if indexed else "notes"]
    require(isinstance(rows, list) and len(rows) <= args.limit)
    metrics = {"returned": len(rows)}
    if command == "search" and (indexed or ctl):
        if ctl:
            require(data["status"] == "ok")
        # Older NotesCLI builds return hits without index-wide counters.
        metrics["coverage"] = (None if indexed and "coverage" not in data else
                               coverage(data["coverage"], ctl, len(rows), args))
    if not ctl:
        metrics["has_more"] = bool(data.get("nextCursor"))
    ids, unlocked = [], []
    for row in rows:
        identifier = row["identifier"] if ctl else row["noteID"] if indexed else row["id"]["uuid"]
        require(isinstance(identifier, str) and identifier)
        ids.append(identifier.lower())
        if command in ("list", "notes") and row.get("isLocked") is False:
            unlocked.append(identifier)
    require(len(set(ids)) == len(rows))
    return metrics, tuple(ids), tuple(unlocked)


def measure(args, label, commands, *, run=invoke, verify=None):
    samples = {name: [] for name in commands}
    baseline = {}
    order = list(commands)
    for _ in range(args.runs + 1):
        for name in order:
            argv = commands[name]
            try:
                ms, output = run(argv, args.timeout)
                result = decode(name, argv, output, args)
                if verify is not None:
                    verify(name, argv, output, result)
                if result != baseline.setdefault(name, result):
                    raise Failure("results or coverage changed during measurement")
            except Failure as error:
                raise Failure(f"{label} ({name}): {error}") from None
            except (ValueError, KeyError, TypeError, AttributeError, RecursionError):
                raise Failure(f"{label} ({name}): invalid response; output withheld") from None
            samples[name].append(ms)
        order = order[1:] + order[:1]
    report = {}
    for name, times in samples.items():
        metrics, ids, _ = baseline[name]
        report[name] = {**timing(times), **metrics}
        if name != "notesctl" and commands[name][1] in ("list", "search"):
            report[name]["shared_with_notesctl"] = len(set(ids).intersection(baseline["notesctl"][1]))
    return report, {name: values[2] for name, values in baseline.items()}


def compare(args, cli):
    ctl = executable("notesctl" if args.notesctl is None else args.notesctl, "notesctl")
    if os.path.samefile(cli, ctl):
        raise Failure("Select two distinct executables.")
    if (os.getenv("NOTESCLI_BACKEND", "default") != "default" or
            os.getenv("NOTESCTL_STORE_PATH") or os.getenv("NOTESCTL_STORE_DIR")):
        raise Failure("A backend or store override could point the tools at different libraries.")
    return {"mode": "live", **workloads(args, cli, ctl, measure)}


def workloads(args, cli, ctl, measure):
    report = {"runs": args.runs, "limit": args.limit, "scan_limit": args.scan_limit}
    report["startup"], _ = measure(args, "startup", {"notescli": [cli, "--version"], "notesctl": [ctl, "--version"]})
    page = ["--limit", str(args.limit), "--json"]
    report["list"], unlocked = measure(args, "list", {
        "notescli": [cli, "list", *page, "--read-only"], "notesctl": [ctl, "notes", *page]})
    if args.show:
        common = {x.lower() for x in unlocked["notesctl"]}
        ref = next((x for x in unlocked["notescli"] if x.lower() in common and
                    re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", x)), None)
        if ref:
            report["show"], _ = measure(args, "show", {
                "notescli": [cli, "show", ref, "--json", "--read-only"], "notesctl": [ctl, "show", ref, "--json"]})
        else:
            report["show"] = {"skipped": "no common unlocked UUID on the first page"}
    report["search"] = []
    for number, query in enumerate(args.query, start=1):
        commands = {
            "notescli_plain": [cli, "search", query, *page, "--read-only"],
            "notesctl": [ctl, "search", query, *page, "--report", "--scan-limit", str(args.scan_limit)],
        }
        if args.indexed:
            commands["notescli_indexed"] = [*commands["notescli_plain"], "--index"]
        result, _ = measure(args, f"search {number}", commands)
        report["search"].append({"query_number": number, **result})
    return report


def synthetic(args, cli):
    fields = ["startup_ms", "snapshot_ms", "list_ms", "index_ms", "unchanged_index_ms", "search_ms"]
    direct = ["direct_list_ms", "direct_show_ms"]
    samples = {"process": []}
    for i in range(args.runs + 1):
        elapsed, output = invoke([cli, "benchmark", "--count", str(args.count), "--backend", "fake",
                                  "--read-only", "--json"], args.timeout)
        data = json.loads(output)
        require(data["notes"] == args.count)
        if i == 0 and any(k in data for k in direct):
            fields.extend(direct)
        samples["process"].append(elapsed)
        for key in fields:
            value = data[key]
            require(type(value) in (int, float) and math.isfinite(value) and value >= 0)
            samples.setdefault(key[:-3], []).append(value)
    version_command = [cli, "--version"]
    _, output = invoke(version_command, args.timeout)
    version, _, _ = decode("notescli", version_command, output, args)
    process = timing(samples.pop("process"))
    return {"mode": "synthetic_notescli_only", **version, "notes": args.count, "runs": args.runs,
            "process": process, "internal": {k: timing(v) for k, v in samples.items()}}


if __name__ == "__main__":
    try:
        args = options()
        cli = executable(args.notescli, "notescli")
        print(json.dumps(synthetic(args, cli) if args.synthetic else compare(args, cli), indent=2))
    except Failure as error:
        sys.exit(str(error))
    except (OSError, ValueError, KeyError, TypeError, RecursionError, OverflowError):
        sys.exit("Invalid benchmark or executable; details withheld.")
    except KeyboardInterrupt:
        sys.exit("Interrupted.")
