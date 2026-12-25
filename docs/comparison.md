# Compare NotesCLI and NotesCTL reads

**Both tools read the same database of fictional notes.** The tests ran on an Apple M5 Pro with 24 GB of memory, macOS 27.2.1 and Python 3.15.2. They used direct reads, without opening Apple Notes, starting background helpers or changing permissions.

## Results on 1,000 synthetic notes

The local NotesCLI 1.2.0 release build listed 10 notes in **24.66 ms** and opened the newest note in **24.61 ms** at the median. NotesCTL 1.0.1, run from source, took **71.78 ms** and **77.08 ms**. Both tools listed the same notes, showed the same text and returned the same matches on the first page of each search.

NotesCLI took longer on the very first launch: `--version` took 250.78 ms against 80.99 ms for NotesCTL. NotesCLI had lower median times on repeated launches for every command tested.

Each cell shows **first run / median / 95th percentile**, in milliseconds. The last two numbers use 20 further launches per command. All 315 launches include the time to start the sandbox and the program and to write the result. The script prepares the database and Python import cache before timing.

| Command | NotesCLI | NotesCTL | NotesCLI with index |
| --- | ---: | ---: | ---: |
| `--version` | 250.78 / 15.69 / 16.03 | 80.99 / 56.78 / 62.45 | |
| List 10 | 25.98 / 24.66 / 29.76 | 88.65 / 71.78 / 79.21 | |
| Show newest note | 26.17 / 24.61 / 28.34 | 69.53 / 77.08 / 100.15 | |
| `coffee` (10 returned) | 40.87 / 30.40 / 32.81 | 87.59 / 76.82 / 83.30 | 63.58 / 22.28 / 25.81 |
| `marigold` (1 returned) | 45.13 / 43.25 / 50.29 | 97.07 / 98.97 / 126.19 | 21.13 / 22.91 / 28.25 |
| `qzxbenchmarkmiss` (0 returned) | 46.53 / 40.04 / 44.25 | 94.57 / 93.45 / 95.24 | 23.70 / 22.91 / 24.85 |

NotesCTL examined 91 notes to find 10 of the 100 `coffee` matches. It examined all 1,000 for each other query. NotesCLI built its temporary index during the first indexed `coffee` search. Later searches reused it. The index covered all 1,000 notes and reported 100, 1 and 0 matches respectively, with no locked or unavailable text. Only the last query triggered a second search for spelling variants.

**Scan limit check:** With `--count 5001 --runs 2 --scan-limit 5000`, NotesCTL reported one unexamined note and missed `marigold`. Raising its scan limit to `5001` found it. NotesCLI found the oldest note with and without the index in both tests. The index covered all 5,001 notes. These checks tested coverage only.

Early tests on 5,001 notes exposed intermittent `snapshot_read_failed` errors. NotesCLI removed its private database copy while SQLite still needed it to read some note bodies. NotesCLI now keeps each copy until its last reader closes and removes cached copies on normal exit. The comparison keeps the database's original page layout and stops if a command leaves a private copy behind. In 30 extra rounds, NotesCLI found the oldest note and cleaned up its copy every time.

These short text notes cannot predict performance with attachments, locked notes, cloud sync or background helpers. Failed runs contribute no timings.

These measurements used the Apple silicon build of 1.2.0 before the permission screens were combined. Its SHA-256 fingerprint is `189ea37b6aa65d0a3d91ef23d01b64865635007700ab71d8d0ecc64681169ec7`.

## NotesCLI at larger library sizes

The built-in `benchmark` command creates a separate database of short notes. Each body contains the word `benchmark`. These are median times **inside the running program**, in milliseconds. Listing reads five recent notes. Opening reads one note. Each uses its own private database copy. Search ranks all matches and returns ten.

| Notes | List 5 | Open 1 | Load full snapshot | Build index | Check unchanged index | Search index |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | 2.91 | 1.10 | 5.79 | 16.17 | 0.54 | 1.83 |
| 10,000 | 4.76 | 2.19 | 52.95 | 136.50 | 0.70 | 14.50 |
| 50,000 | 12.89 | 7.49 | 342.66 | 696.18 | 0.86 | 72.63 |

The 1,000-note row uses 20 runs after one initial run. The larger rows use five runs each. Median peak memory, including database setup, was 50.48 MiB at 10,000 notes and 194.70 MiB at 50,000 notes. One MiB is 1,048,576 bytes.

To repeat the larger runs with an optimized build:

```sh
for count in 10000 50000; do
  for run in 1 2 3 4 5; do
    .build/release/notescli benchmark --count "$count" --json
  done
done
```

## Reproduce the isolated comparison

Use an existing NotesCLI build, macOS with `/usr/bin/sandbox-exec`, Homebrew Python 3.13 or newer and a local copy of [NotesCTL 1.0.1 at commit `021ac774`](https://github.com/viticci/notesctl/tree/021ac7740c3628c0fe0da962a9edf33585d5d971). Set `NOTESCTL_SOURCE` to the root of that source tree. From this repository's root:

```sh
python3 -I -S -B scripts/compare_isolated.py \
  --notesctl-source "$NOTESCTL_SOURCE" --notescli .build/release/notescli \
  --count 1000 --runs 20 --limit 10 --scan-limit 5000 --indexed
```

The script has no live mode. It downloads and installs nothing. Use `--notescli .build/debug/notescli` for a debug build. Omit `--indexed` to skip the temporary index. Each run includes `--version`, list, show and three fixed searches. A failed command or wrong answer stops the comparison.

The database holds one local account, one folder and short, compressed text notes. Only the bodies contain the query words. `coffee` occurs in the newest note and every tenth note after it. `marigold` occurs only in the oldest note. `qzxbenchmarkmiss` never occurs. The script checks the expected identifiers, the full text of the newest note, NotesCTL's scan counts and any index counts that NotesCLI supplies. It allows indexed search to rank matches in a different order.

### Isolation and source review

The script copies only `bin/notesctl` and the 28 Python modules listed in `scripts/compare_isolated.py`. It checks their combined SHA-256 fingerprint against the reviewed source before preparing Python's import cache. It leaves out native helpers, optional server commands, settings and any existing Python cache. NotesCTL runs its original launcher with Python's standard library and no site packages.

Each comparison uses a fresh private directory for the executables, `HOME`, `CFFIXED_USER_HOME`, temporary files and the optional index. Both tools use direct reads. NotesCTL receives an explicit `NOTESCTL_STORE_PATH`. NotesCLI finds the same file under its temporary home. The script checks the database, makes it read-only and verifies its contents stayed unchanged after the run.

The macOS sandbox blocks access by default. Before launching either tool, the script checks how Foundation resolves the home and temporary directories. It asks the sandbox whether it blocks access to example user files, the privacy and preferences services, Apple events, helper processes and network connections. An unsupported environment or failed check stops the run. Both tools can write temporary files for SQLite. Only NotesCLI with `--indexed` can write the temporary index. The script removes the comparison directory on exit.

## Other tests without Apple Notes

Run the tests with Python 3.9 or later. They check the synthetic data, source verification, sandbox arguments and failure handling. Mock commands exercise the comparison, including incomplete scans and errors. Their timings say nothing about either product's speed.

```sh
python3 -B scripts/compare_test.py -v
```

To time an existing NotesCLI release build on a temporary library:

```sh
python3 -B scripts/compare.py --synthetic --count 1000 --runs 20
```

`synthetic_notescli_only` runs `notescli benchmark` once per sample. `process` includes startup, fixture creation, all the operations and cleanup. `internal` contains the individual timings that NotesCLI reports. `list` reads a snapshot already in memory. Builds that also report `direct_list_ms` and `direct_show_ms` get separate `direct_list` and `direct_show` entries. Missing measurements stay absent.

On the test Mac, the command above measured **52.51 ms median and 53.86 ms at the 95th percentile** for one complete benchmark process. The 1,000-note row above uses its internal timings.

## Signed NotesCLI 1.2.0 from the disk image

This check ran NotesCLI alone on the same Mac after it updated to macOS 27.3.1. The command in the universal archive matched the copy inside the app on the disk image, byte for byte. Its SHA-256 fingerprint is `6c8e9fcb7ed7c7a7b640aaff7b556b4e44f49214f4829681e22a1c298e5c4d10`. The earlier tables show the head-to-head results for a previous build.

On the same 1,000 fictional notes, the first `--version` took 399.01 ms. Over the next 20 launches it took 16.85 ms at the median. Median times from launch to exit were **22.41 ms** to list ten notes, **22.86 ms** to open one and **28.64 ms** to search for `coffee`. The first indexed search took 55.35 ms, including index creation. The next 20 took 20.02 ms at the median. With 5,001 notes, both search methods found the oldest note. All 225 launches left the source databases unchanged and removed their temporary copies.

The built-in `benchmark` command measured the following times in milliseconds inside the running program. Each row shows the median of five runs on a separate set of short notes. Peak memory includes database setup.

| Notes | List 5 | Open 1 | Load full snapshot | Build index | Check unchanged index | Search index | Peak memory (MiB) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | 2.36 | 1.19 | 5.67 | 15.45 | 0.53 | 1.83 | 19.84 |
| 10,000 | 3.75 | 2.14 | 48.71 | 134.76 | 0.63 | 14.49 | 47.02 |
| 50,000 | 11.46 | 7.22 | 337.57 | 690.63 | 0.81 | 72.66 | 191.19 |

## Run on an authorized Mac

Use trusted copies of both commands with existing access to the same local library. The script requires `--live` to read real notes. With no arguments it exits before starting either tool. It never runs setup, changes settings or sends a write command to Notes.

```sh
python3 -B scripts/compare.py --live \
  --notescli .build/release/notescli --notesctl "$HOME/.local/bin/notesctl" \
  --runs 20 --limit 10 --scan-limit 5000 \
  --query coffee --query qzxbenchmarkmiss --show --indexed
```

The example opts into two extra reads:

- `--show` selects the first unlocked note that both lists identify by the same unique identifier (UUID). It skips this test if the pages have no such note. The identifier goes to both commands as an argument.
- `--indexed` lets NotesCLI create or refresh its normal local search cache. That cache can contain note text. Omit this flag to compare plain searches alone.

Use non-sensitive queries. The shell can save them in history, and local process viewers may see queries and the `show` identifier. The script keeps child output in memory, discards child diagnostics and prints only the report or a short error. The report omits queries, titles, bodies, identifiers, paths, cursors and sync warnings. Review the aggregate counts before sharing them.

The default executables are `.build/release/notescli` and `notesctl` on `PATH`. Each process has a 120-second timeout; override it with `--timeout`. Repeat `--query` for simple words or phrases without Boolean operators. The example shows the default queries and sizes. `query_number` follows input order, starting at 1.

## Read the report

Each command starts a new process. The script times startup through exit, including writing the JSON response to a pipe. It parses the response after stopping the timer. It runs the tools one at a time and rotates which goes first each round. `startup` times `--version` separately. Every other command still includes startup.

`first_ms` records the first invocation of each command in milliseconds. This can include building the index. The script leaves existing caches alone between runs, so the first invocation may already benefit from a warm cache. `median_ms` and `p95_ms` cover the next `--runs` invocations. The 95th percentile is the 19th fastest of 20 runs. The script stops on a failed command, limited NotesCLI Automation access, inconsistent coverage or changing result identifiers within a workload.

Check `returned` and `shared_with_notesctl` alongside timing. The latter counts identifiers common to the two returned pages, regardless of order. A matching count alone cannot establish equal results or equal search coverage.

| Workload | What the tools do |
| --- | --- |
| List | `notescli list` and `notesctl notes` return up to `--limit` recent notes. |
| Show | Both run `show` on one shared note. The tools include different details in their JSON. |
| Plain NotesCLI search | `notescli search` checks titles, snippets, body text and searchable attachment text. It can stop once it knows whether another page exists. `has_more` reports that fact. The command gives no exact scan count. |
| NotesCTL text search | `notesctl search --report` checks titles and decoded body text in recent-first order. It scans up to 5,000 active local notes by default. Set `--scan-limit 10000` for its maximum. It can stop earlier at `--limit` matches. Check `scannedNotes`, `candidateNotes`, `bodyUnavailableNotes` and `stopReason`. |
| Indexed NotesCLI search | `notescli search --index` checks the index for changes and ranks all matches before returning a page. Compare `indexedNotes` and `matchingNotes` with `returned`. `lockedBodies`, `unavailableBodies` and `usedTypoFallback` explain other differences. `coverage: null` means the build omitted those counts. |

The script sends the same text and page size to every search. A capped scan can miss older matches. A complete scan can still encounter unavailable bodies. A faster first page alone does not prove a faster full-library search.

NotesCTL command forms and coverage fields were checked against [the command reference](https://github.com/viticci/notesctl/blob/021ac7740c3628c0fe0da962a9edf33585d5d971/docs/commands.md#search) and [the search implementation](https://github.com/viticci/notesctl/blob/021ac7740c3628c0fe0da962a9edf33585d5d971/notesctl/store.py#L1998-L2080) for version 1.0.1.
