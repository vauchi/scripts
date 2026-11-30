#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
"""Keep one open tracking issue per advisory and repository in vauchi/private.

A failing default-branch or scheduled cargo-audit must reach triage even when
the advisory no longer reds merge requests (ADR-086 items 3 and 4,
vauchi/private#1413). For each finding in a `cargo audit --json` report this
opens the advisory's issue, or comments on it when it is already open.

The issue carries a key of advisory ID and repository in an HTML comment, and
the search for it runs before every creation, so a retry or a lost creation
response comments instead of opening a second issue. When concurrent
pipelines did open two, the oldest stays and the others are closed as its
duplicates. Any API failure fails the run, which reports again next time.

A triage is a comment starting with "Triage:", which the issue asks for. With
--escalate-to, an issue still without one a day after it opened is escalated
once: the owner is mentioned on it and priority::medium becomes
priority::high (ADR-086 item 4).

Usage:
    advisory-tracking-issue.py --audit-json FILE --repository GROUP/PROJECT
        --pipeline-url URL [--project vauchi/private] [--escalate-to HANDLE]

Environment: ADVISORY_ISSUE_TOKEN (a token that may write issues in
--project) and CI_API_V4_URL.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from datetime import datetime, timedelta, timezone
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable

LABELS = ["type::chore", "priority::medium"]
TRIAGE_WINDOW = timedelta(days=1)


class GitLabError(RuntimeError):
    pass


class GitLabApi:
    def __init__(self, base_url: str, token: str,
                 opener: Callable = urllib.request.urlopen) -> None:
        self.base_url = base_url.rstrip("/")
        self.token = token
        self.opener = opener

    def _call(self, method: str, path: str, query: dict | None = None,
              form: dict | None = None):
        url = f"{self.base_url}{path}"
        if query:
            url += "?" + urllib.parse.urlencode(query)
        data = urllib.parse.urlencode(form).encode() if form else None
        request = urllib.request.Request(url, data=data, method=method)
        request.add_header("PRIVATE-TOKEN", self.token)
        try:
            with self.opener(request, timeout=30) as response:
                return json.loads(response.read() or b"null")
        except urllib.error.HTTPError as error:
            body = error.read().decode("utf-8", "replace")[:300]
            raise GitLabError(f"{method} {path}: HTTP {error.code} {body}") from error
        except urllib.error.URLError as error:
            raise GitLabError(f"{method} {path}: {error.reason}") from error

    @staticmethod
    def _project(project: str) -> str:
        return "/projects/" + urllib.parse.quote(project, safe="")

    def open_issues(self, project: str, search: str) -> list[dict]:
        return self._call("GET", f"{self._project(project)}/issues", query={
            "state": "opened", "in": "description", "search": search, "per_page": 100,
        })

    def create_issue(self, project: str, title: str, description: str,
                     labels: list[str]) -> dict:
        return self._call("POST", f"{self._project(project)}/issues", form={
            "title": title, "description": description, "labels": ",".join(labels),
        })

    def comment(self, project: str, iid: int, body: str) -> None:
        self._call("POST", f"{self._project(project)}/issues/{iid}/notes", form={"body": body})

    def close(self, project: str, iid: int) -> None:
        self._call("PUT", f"{self._project(project)}/issues/{iid}",
                   form={"state_event": "close"})

    def issue_notes(self, project: str, iid: int) -> list[dict]:
        return self._call("GET", f"{self._project(project)}/issues/{iid}/notes",
                          query={"per_page": 100, "sort": "asc"})

    def update_labels(self, project: str, iid: int, add: list[str],
                      remove: list[str]) -> None:
        self._call("PUT", f"{self._project(project)}/issues/{iid}", form={
            "add_labels": ",".join(add), "remove_labels": ",".join(remove),
        })


def findings(audit: dict) -> list[str]:
    """Every advisory ID the report fails on: vulnerabilities and warnings."""
    entries = list(audit.get("vulnerabilities", {}).get("list", []))
    for warnings in (audit.get("warnings") or {}).values():
        entries += warnings
    return sorted({entry["advisory"]["id"] for entry in entries if entry.get("advisory")})


def issue_key(advisory_id: str, repository: str) -> str:
    return f"advisory-key: {advisory_id} {repository}"


def needs_escalation(gitlab, project: str, issue: dict, now: datetime) -> bool:
    """Open a day or more, never escalated, and no comment starts with Triage:."""
    if "priority::high" in issue.get("labels", []):
        return False
    opened = datetime.fromisoformat(issue["created_at"].replace("Z", "+00:00"))
    if now - opened < TRIAGE_WINDOW:
        return False
    return not any(
        not note.get("system") and (note.get("body") or "").lstrip().startswith("Triage:")
        for note in gitlab.issue_notes(project, issue["iid"])
    )


def report_finding(gitlab, project: str, advisory_id: str, repository: str,
                   pipeline_url: str, escalate_to: str | None = None,
                   now: datetime | None = None) -> str:
    """Open the finding's issue, or comment on it and escalate an untriaged one.

    Returns "created", "commented" or "escalated"."""
    key = issue_key(advisory_id, repository)
    marker = f"<!-- {key} -->"
    matching = [issue for issue in gitlab.open_issues(project, key)
                if marker in (issue.get("description") or "")]
    if not matching:
        gitlab.create_issue(
            project,
            f"{advisory_id} in {repository}",
            f"{marker}\n\n`cargo audit` fails on {advisory_id} in {repository}: "
            f"{pipeline_url}\n\nTriage within one calendar day (ADR-086 item 4): "
            "record reachability and a proposed disposition in a comment, and "
            "start it with `Triage:`.",
            LABELS,
        )
        return "created"
    oldest, *duplicates = sorted(matching, key=lambda i: (i.get("created_at", ""), i["iid"]))
    for duplicate in duplicates:
        gitlab.comment(project, duplicate["iid"], f"Duplicate of #{oldest['iid']}")
        gitlab.close(project, duplicate["iid"])
    gitlab.comment(project, oldest["iid"], f"Still failing: {pipeline_url}")
    if escalate_to and needs_escalation(gitlab, project, oldest,
                                        now or datetime.now(timezone.utc)):
        gitlab.comment(
            project, oldest["iid"],
            f"@{escalate_to} no `Triage:` comment one day after this finding opened "
            "(ADR-086 item 4); priority raised to high.",
        )
        gitlab.update_labels(project, oldest["iid"], ["priority::high"], ["priority::medium"])
        return "escalated"
    return "commented"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--audit-json", type=Path, required=True)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--pipeline-url", required=True)
    parser.add_argument("--project", default="vauchi/private")
    parser.add_argument("--escalate-to", default=None,
                        help="handle to notify when a finding is untriaged after a day")
    args = parser.parse_args(argv)

    token = os.environ.get("ADVISORY_ISSUE_TOKEN", "")
    base_url = os.environ.get("CI_API_V4_URL", "")
    if not token or not base_url:
        print("ERROR: ADVISORY_ISSUE_TOKEN and CI_API_V4_URL are required", file=sys.stderr)
        return 1
    try:
        audit = json.loads(args.audit_json.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        print(f"ERROR: cannot read {args.audit_json}: {error}", file=sys.stderr)
        return 1

    gitlab = GitLabApi(base_url, token)
    failed = False
    for advisory_id in findings(audit):
        try:
            action = report_finding(gitlab, args.project, advisory_id,
                                    args.repository, args.pipeline_url,
                                    escalate_to=args.escalate_to)
            print(f"{advisory_id}: {action}")
        except GitLabError as error:
            print(f"ERROR: {advisory_id}: {error}", file=sys.stderr)
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
