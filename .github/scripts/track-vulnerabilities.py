"""One GitHub issue per security-scan finding, kept in step with the scan.

  track-vulnerabilities.py osv osv.json          dependency findings (osv-scanner), label
                                                 `dependency-vulnerability`
  track-vulnerabilities.py gitleaks leaks.json   secrets in git history (gitleaks), label
                                                 `secret-in-history`

The scanners and their logs are public, so every finding is filed in the open: the issue adds the
dated history, not new information. Secret issues name the rule, file and commit, never the value.

Dependency findings, for issues labelled `dependency-vulnerability`:
  - a finding with no issue gets one (a closed one is reopened if it comes back);
  - a finding accepted in osv-scanner.toml gets its issue closed as not planned, with the reason
    and end date (it reopens when the scan reports it again after that date);
  - an issue whose finding is gone (the package was upgraded) is closed as completed.
Every change is a comment linking the scan run, so each issue is the finding's history.

Secrets: a finding gets an issue saying to rotate the key; the issue closes once the finding's
fingerprint is in .gitleaksignore (rotated, or not a real secret), since history can't change.

GH_TOKEN, GITHUB_REPOSITORY and RUN_URL come from the environment.
"""

import json
import os
import subprocess
import sys
import tomllib

LABEL = "dependency-vulnerability"
RUN_URL = os.environ.get("RUN_URL", "")


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def marker(vuln_id: str, package: str) -> str:
    return f"<!-- osv:{vuln_id}:{package} -->"


def findings(report: dict) -> dict:
    """{marker: (vuln_id, package, version, ecosystem, summary, source)}"""
    out = {}
    for result in report.get("results", []):
        source = result.get("source", {}).get("path", "").removeprefix("/github/workspace/")
        for pkg in result.get("packages", []):
            p = pkg.get("package", {})
            for v in pkg.get("vulnerabilities", []):
                key = marker(v["id"], p.get("name", "?"))
                out[key] = (v["id"], p.get("name", "?"), p.get("version", "?"), p.get("ecosystem", "?"),
                            v.get("summary", ""), source)
    return out


def accepted() -> dict:
    try:
        entries = tomllib.load(open("osv-scanner.toml", "rb")).get("IgnoredVulns", [])
    except FileNotFoundError:
        return {}
    return {e["id"]: e for e in entries if e.get("id")}


def secrets(path: str) -> None:
    label = "secret-in-history"
    leaks = json.load(open(path)) if os.path.getsize(path) else []
    try:
        ignored = {l.strip() for l in open(".gitleaksignore") if l.strip() and not l.startswith("#")}
    except FileNotFoundError:
        ignored = set()
    gh("label", "create", label, "--color", "B60205", "--force",
       "--description", "A secret found in git history by the security scan")
    issues = json.loads(gh("issue", "list", "--label", label, "--state", "all", "--limit", "500",
                           "--json", "number,state,body"))
    by_fp = {}
    for issue in issues:
        for line in (issue.get("body") or "").splitlines():
            if line.startswith("<!-- gitleaks:"):
                by_fp[line.strip().removeprefix("<!-- gitleaks:").removesuffix(" -->")] = issue
    for leak in leaks:
        fp = leak.get("Fingerprint", "")
        if not fp or fp in ignored or fp in by_fp:
            continue
        commit = leak.get("Commit", "")[:7]
        body = (f"The security scan found a possible secret (rule `{leak.get('RuleID')}`) in "
                f"`{leak.get('File')}` line {leak.get('StartLine')}, committed in {commit}.\n\n"
                f"Removing it from the code doesn't help: it stays in git history. Rotate it first, then add "
                f"this fingerprint to `.gitleaksignore` (or add it there if it isn't a real secret), which "
                f"closes this issue:\n\n```\n{fp}\n```\n\nFound by {RUN_URL}\n\n<!-- gitleaks:{fp} -->")
        gh("issue", "create", "--title", f"Possible secret in {leak.get('File')} ({commit})",
           "--label", label, "--body", body)
    for fp, issue in by_fp.items():
        if fp in ignored and issue["state"] == "OPEN":
            gh("issue", "close", str(issue["number"]), "--reason", "completed", "--comment",
               f"Fingerprint added to `.gitleaksignore` (rotated, or not a real secret). ({RUN_URL})")


def main() -> None:
    if sys.argv[1] == "gitleaks":
        return secrets(sys.argv[2])
    path = sys.argv[2]
    report = json.load(open(path)) if os.path.getsize(path) else {}
    found = findings(report)
    ok = accepted()
    gh("label", "create", LABEL, "--color", "B60205", "--force",
       "--description", "A known vulnerability in a dependency, from the security scan")
    issues = json.loads(gh("issue", "list", "--label", LABEL, "--state", "all", "--limit", "500",
                           "--json", "number,state,body"))
    by_marker = {}
    for issue in issues:
        for line in (issue.get("body") or "").splitlines():
            if line.startswith("<!-- osv:"):
                by_marker[line.strip()] = issue

    for key, (vid, name, version, eco, summary, source) in found.items():
        issue = by_marker.get(key)
        if issue is None:
            body = (f"The security scan found **{vid}** in `{name}` {version} ({eco}), from `{source}`.\n\n"
                    f"{summary}\n\nDetails: https://osv.dev/{vid}\n\n"
                    f"The security build fails until the package is upgraded, or the finding is accepted in "
                    f"`osv-scanner.toml` with a reason and an end date. Found by {RUN_URL}\n\n{key}")
            gh("issue", "create", "--title", f"{vid} in {name} {version}", "--label", LABEL, "--body", body)
        elif issue["state"] == "CLOSED":
            gh("issue", "reopen", str(issue["number"]), "--comment", f"Reported again by {RUN_URL}")

    for key, issue in by_marker.items():
        if key in found or issue["state"] == "CLOSED":
            continue
        vid = key.removeprefix("<!-- osv:").split(":", 1)[0]
        if vid in ok:
            e = ok[vid]
            gh("issue", "close", str(issue["number"]), "--reason", "not planned", "--comment",
               f"Accepted in `osv-scanner.toml` until {e.get('ignoreUntil')}: {e.get('reason')} ({RUN_URL})")
        else:
            gh("issue", "close", str(issue["number"]), "--reason", "completed", "--comment",
               f"No longer reported: the package was upgraded or the advisory withdrawn. ({RUN_URL})")


if __name__ == "__main__":
    main()
