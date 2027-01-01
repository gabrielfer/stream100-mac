#!/bin/zsh
# Runs the tests, measures how much of the code they go through, and fails below the goal.
#   ./coverage.sh             the table and the result
#   ./coverage.sh --missing   also every piece of the code that no test goes through
# It counts regions (each side of a decision), not lines: here a single line often holds several decisions.
set -e
cd "${0:A:h}"
[[ -z "$DEVELOPER_DIR" && -d /Applications/Xcode.app ]] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test --enable-code-coverage
REPORT=$(swift test --enable-code-coverage --show-codecov-path)
python3 - "$REPORT" "$1" <<'PY'
import json, os, sys

GOAL = 90   # of the whole app: no file is left out, and new files count from the start
data = json.load(open(sys.argv[1]))["data"][0]
files = {os.path.basename(f["filename"]): f["summary"] for f in data["files"] if "/Sources/" in f["filename"]}
share = lambda names, what: 100 * sum(files[n][what]["covered"] for n in names) / max(1, sum(files[n][what]["count"] for n in names))
print("\n                          regions   lines")
for n in sorted(files): print(f"  {n:<22} {share([n], 'regions'):6.1f}%  {share([n], 'lines'):5.1f}%")
if sys.argv[2] == "--missing":
    hits = {}
    for f in data["functions"]:
        if "/Sources/" not in f["filenames"][0]: continue
        for l1, c1, l2, c2, count, *_, kind in f["regions"]:
            if kind == 0: key = (f["filenames"][0], l1, c1, l2, c2); hits[key] = hits.get(key, 0) + count
    print("\nNo test goes through")
    for (path, l1, c1, l2, c2), count in sorted(hits.items()):
        if not count: print(f"  {os.path.relpath(path)}:{l1}  " + open(path).read().split("\n")[l1 - 1][c1 - 1:c2 - 1 if l1 == l2 else None][:120])
got = share(files, "regions")
result = f"Whole app: {got:.1f}% of the regions (goal: {GOAL}%), {share(files, 'lines'):.1f}% of the lines."
print("\n" + result)
if os.environ.get("GITHUB_STEP_SUMMARY"): open(os.environ["GITHUB_STEP_SUMMARY"], "a").write(result + "\n")
sys.exit(0 if got >= GOAL else "Below the goal: add tests for what this change does. ./coverage.sh --missing shows where.")
PY
