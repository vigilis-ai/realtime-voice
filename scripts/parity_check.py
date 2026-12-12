#!/usr/bin/env python3
"""Engine parity checks for realtime-voice. Fails when the engines drift apart unnoticed.

The rule (README → "Engines move together"): Swift, Kotlin and web are one library. A change to what one engine does is made to the others in the same piece of
work, or the commit says why not.

Checks:
  commits    A commit that changes one engine's source but not the other's has a `Parity:`
             trailer saying why. Same for the two fake servers the scenario tests use: they
             must follow the same rules (docs/scenarios/README.md).
  scenarios  Every docs/scenarios/*.json has a record for every engine: its log, or
             "unsupported" saying what the engine lacks. (The tests compare the logs; this
             catches a scenario added for one engine only.)

Usage:
  scripts/parity_check.py all <base> <head>      # CI: every check over a commit range
  scripts/parity_check.py commit-msg <msg-file>  # git commit-msg hook: staged changes + message
  scripts/parity_check.py scenarios              # one static check

Commit trailers:
  Parity: kotlin in <sha> | Parity: swift in <sha> | Parity: web in <sha> | Parity: same change, next commit
  Parity: plumbing <what>   (the same feature built twice: WebRTC on iOS vs Android, threading…)
  Parity: engine-only bug <what>   (the bug existed in that engine alone)
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINES = {
    "swift": ("swift/Sources/",),
    "kotlin": ("android/realtimevoice/src/main/",),
    "web": ("react/src/",),
}
FAKE_SERVERS = (
    "swift/Tests/RealtimeVoiceKitTests/FakeRealtimeServer.swift",
    "android/realtimevoice/src/test/kotlin/ai/vigilis/realtimevoice/FakeRealtimeServer.kt",
    "react/test/FakeRealtimeServer.ts",
)
TRAILER = re.compile(r"^Parity:\s*\S", re.M | re.I)

problems: list[str] = []


def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=ROOT, check=True, capture_output=True, text=True).stdout


def check_change(label: str, files: list[str], message: str) -> None:
    touched = {name for name, prefixes in ENGINES.items() if any(f.startswith(prefixes) for f in files)}
    has_trailer = bool(TRAILER.search(message))
    if touched and touched != set(ENGINES) and not has_trailer:
        missing = ", ".join(sorted(set(ENGINES) - touched))
        problems.append(f"{label}: changes the {', '.join(sorted(touched))} engine but not {missing}. "
                        f"Make the same change there, or add a `Parity:` trailer saying why "
                        f"(see scripts/parity_check.py).")
    servers = [s for s in FAKE_SERVERS if s in files]
    if servers and len(servers) < len(FAKE_SERVERS) and not has_trailer:
        problems.append(f"{label}: changes {', '.join(servers)} but not every fake server. They "
                        f"must follow the same rules; change all of them.")


def check_commits(base: str, head: str) -> None:
    known = bool(base) and set(base) != {"0"} and subprocess.run(
        ["git", "cat-file", "-e", f"{base}^{{commit}}"], cwd=ROOT, capture_output=True).returncode == 0
    if not known:  # first push, or the old head is gone after a force-push: check this commit
        shas = [head]
    else:
        shas = git("rev-list", "--no-merges", f"{base}..{head}").split()
    for sha in shas:
        files = git("diff-tree", "--no-commit-id", "--name-only", "-r", "--root", sha).split()
        message = git("log", "-1", "--format=%B", sha)
        check_change(f"commit {sha[:8]}", files, message)


def check_scenarios() -> None:
    files = sorted((ROOT / "docs/scenarios").glob("*.json"))
    if not files:
        problems.append("scenarios: none in docs/scenarios")
    for f in files:
        try:
            engines = json.loads(f.read_text()).get("engines", {})
        except json.JSONDecodeError as e:
            problems.append(f"scenarios: {f.name} isn't valid JSON ({e})")
            continue
        missing = [e for e in ENGINES if not {"log", "unsupported"} & set(engines.get(e, {}))]
        if missing:
            problems.append(f"scenarios: {f.name} has no record for {', '.join(missing)}")


def main(argv: list[str]) -> int:
    mode = argv[1] if len(argv) > 1 else ""
    if mode == "all" and len(argv) == 4:
        check_scenarios()
        check_commits(argv[2], argv[3])
    elif mode == "commit-msg" and len(argv) == 3:
        message = Path(argv[2]).read_text()
        staged = git("diff", "--cached", "--name-only").split()
        check_change("this commit", staged, message)
        check_scenarios()
    elif mode == "scenarios":
        check_scenarios()
    else:
        print(__doc__)
        return 2
    for p in problems:
        print(f"✗ {p}", file=sys.stderr)
    if not problems:
        print("✓ engines in step")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
