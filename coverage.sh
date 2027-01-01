#!/bin/zsh
# Runs the tests, measures how much of the code they go through, and fails below the goal.
#   ./coverage.sh             the table and the result
#   ./coverage.sh --missing   also every piece of the code under the goal that no test goes through
# It counts regions (each side of a decision), not lines: here a single line often holds several decisions.
set -e
cd "${0:A:h}"
[[ -z "$DEVELOPER_DIR" && -d /Applications/Xcode.app ]] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test --enable-code-coverage
REPORT=$(swift test --enable-code-coverage --show-codecov-path)
python3 - "$REPORT" "$1" <<'PY'
import json, os, sys

GOAL = 90
# Everything counts for the goal, new files too, except these. They only pass orders to macOS, to the device or to a window,
# so nothing but the real thing can answer for them. Decisions do not belong in them.
OUTSIDE = {
    "stream100.c": "USB", "Device.swift": "USB, except for reading the reports, which is tested",
    "CoreAudio.swift": "sound", "DiscordWindow.swift": "Accessibility", "SpotifyApp.swift": "Apple Events", "SystemActions.swift": "keys, Keychain, other apps",
    "App.swift": "windows", "Views.swift": "windows", "Theme.swift": "colors", "SelfTest.swift": "diagnosis by hand", "Simulate.swift": "diagnosis by hand",
}
data = json.load(open(sys.argv[1]))["data"][0]
files = {os.path.basename(f["filename"]): f["summary"] for f in data["files"] if "/Sources/" in f["filename"]}
share = lambda names, what: 100 * sum(files[n][what]["covered"] for n in names) / max(1, sum(files[n][what]["count"] for n in names))
inside = sorted(n for n in files if n not in OUTSIDE)
print("\nUnder the goal            regions   lines")
for n in inside: print(f"  {n:<22} {share([n], 'regions'):6.1f}%  {share([n], 'lines'):5.1f}%")
print("Outside (needs the real thing)")
for n in sorted(files.keys() - set(inside)): print(f"  {n:<22} {share([n], 'regions'):6.1f}%  {share([n], 'lines'):5.1f}%   {OUTSIDE[n]}")
if sys.argv[2] == "--missing":
    hits = {}
    for f in data["functions"]:
        if os.path.basename(f["filenames"][0]) not in inside: continue
        for l1, c1, l2, c2, count, *_, kind in f["regions"]:
            if kind == 0: key = (f["filenames"][0], l1, c1, l2, c2); hits[key] = hits.get(key, 0) + count
    print("\nNo test goes through")
    for (path, l1, c1, l2, c2), count in sorted(hits.items()):
        if not count: print(f"  {os.path.relpath(path)}:{l1}  " + open(path).read().split("\n")[l1 - 1][c1 - 1:c2 - 1 if l1 == l2 else None][:120])
got = share(inside, "regions")
result = f"Code that decides: {got:.1f}% of the regions (goal: {GOAL}%). Whole app: {share(files, 'regions'):.1f}%, or {share(files, 'lines'):.1f}% of the lines."
print("\n" + result)
if os.environ.get("GITHUB_STEP_SUMMARY"): open(os.environ["GITHUB_STEP_SUMMARY"], "a").write(result + "\n")
sys.exit(0 if got >= GOAL else "Below the goal: add tests for what this change decides. ./coverage.sh --missing shows where.")
PY
