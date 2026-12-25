#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product notescli --force-resolved-versions
mkdir -p .build/benchmarks
for count in 1000 10000 50000; do
    .build/release/notescli benchmark --count "$count" --json | tee ".build/benchmarks/$count.json"
done

# Compare within this run. A 5x larger library should stay far below the 25x
# cost of scanning every note for every insertion. Allow noise on shared hosts.
python3 - <<'PY'
import json
from pathlib import Path

def result(size):
    data = json.loads(Path(f".build/benchmarks/{size}.json").read_text())
    if data["notes"] != size or data["index_ms"] <= 0:
        raise SystemExit(f"Invalid benchmark for {size} notes")
    return data

small, medium, large = map(result, (1000, 10000, 50000))
if large["index_ms"] > 12 * medium["index_ms"] + 1000:
    raise SystemExit("Indexing grew too fast between 10,000 and 50,000 notes")
PY
