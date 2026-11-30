#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""Contract tests for advisory-tracking-issue.py: a failing default-branch or
scheduled audit leaves exactly one open tracking issue per advisory and
repository in vauchi/private, keyed so that a retry, a lost creation response
or concurrent pipelines never leave two (ADR-086 items 3 and 4,
vauchi/private#1413).

The cargo-audit reports under fixtures/advisory-tracking/ are recorded
`cargo audit --json --deny warnings` output (cli-display and linux-hw,
2026-11-30, no ignores). GitLab is an in-memory stand-in that answers with
the fields of GitLab's issue API the script reads."""

import importlib.util
import io
import json
import urllib.error
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODULE_PATH = HERE.parent / "advisory-tracking-issue.py"
SPEC = importlib.util.spec_from_file_location("advisory_tracking_issue", MODULE_PATH)
assert SPEC and SPEC.loader
TRACK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TRACK)

FIXTURES = HERE / "fixtures" / "advisory-tracking"
PROJECT = "vauchi/private"
REPOSITORY = "vauchi/cli-display"
PIPELINE = "https://gitlab.com/vauchi/cli-display/-/pipelines/1"


class FakeGitLab:
    """Open and closed issues of one project, and every write made to them."""

    def __init__(self, fail_create=False, lose_create_response=False):
        self.issues: list[dict] = []
        self.notes: dict[int, list[str]] = {}
        self.fail_create = fail_create
        self.lose_create_response = lose_create_response

    def seed(self, title, description, created_at="2026-11-30T08:00:00Z"):
        issue = {
            "iid": len(self.issues) + 1000,
            "title": title,
            "description": description,
            "state": "opened",
            "created_at": created_at,
            "labels": ["type::chore", "priority::medium"],
        }
        self.issues.append(issue)
        return issue

    def issue_notes(self, project, iid):
        assert project == PROJECT
        return [{"body": body, "system": False} for body in self.notes.get(iid, [])]

    def update_labels(self, project, iid, add, remove):
        assert project == PROJECT
        issue = next(i for i in self.issues if i["iid"] == iid)
        issue["labels"] = [label for label in issue["labels"] if label not in remove] + add

    def open_issues(self, project, search):
        assert project == PROJECT
        return [i for i in self.issues if i["state"] == "opened"
                and search in (i["description"] or "")]

    def create_issue(self, project, title, description, labels):
        assert project == PROJECT
        if self.fail_create:
            raise TRACK.GitLabError("POST issues: HTTP 500")
        issue = self.seed(title, description)
        issue["labels"] = labels
        if self.lose_create_response:
            raise TRACK.GitLabError("POST issues: connection reset")
        return issue

    def comment(self, project, iid, body):
        assert project == PROJECT
        self.notes.setdefault(iid, []).append(body)

    def close(self, project, iid):
        assert project == PROJECT
        next(i for i in self.issues if i["iid"] == iid)["state"] = "closed"

    def open_for(self, advisory_id, repository=REPOSITORY):
        marker = f"<!-- {TRACK.issue_key(advisory_id, repository)} -->"
        return [i for i in self.issues if i["state"] == "opened" and marker in i["description"]]


def audit(name):
    return json.loads((FIXTURES / f"cargo-audit-{name}.json").read_text(encoding="utf-8"))


def report(gitlab, advisory_id="RUSTSEC-2026-0620"):
    return TRACK.report_finding(gitlab, PROJECT, advisory_id, REPOSITORY, PIPELINE)


def test_findings_name_every_vulnerability_and_warning_once():
    assert TRACK.findings(audit("cli-display")) == [
        "RUSTSEC-2026-0543", "RUSTSEC-2026-0555", "RUSTSEC-2026-0620",
    ]
    assert TRACK.findings(audit("linux-hw")) == ["RUSTSEC-2026-0543", "RUSTSEC-2026-0555"]


def test_a_report_without_findings_names_none():
    clean = audit("linux-hw")
    clean["warnings"] = {}
    assert TRACK.findings(clean) == []


def test_the_key_names_advisory_and_repository():
    assert TRACK.issue_key("RUSTSEC-2026-0620", REPOSITORY) == (
        "advisory-key: RUSTSEC-2026-0620 vauchi/cli-display"
    )
    assert TRACK.issue_key("RUSTSEC-2026-0620", "vauchi/e2e") != TRACK.issue_key(
        "RUSTSEC-2026-0620", REPOSITORY
    )


def test_a_first_finding_opens_exactly_one_issue():
    gitlab = FakeGitLab()
    assert report(gitlab) == "created"
    [issue] = gitlab.open_for("RUSTSEC-2026-0620")
    assert issue["title"] == "RUSTSEC-2026-0620 in vauchi/cli-display"
    assert PIPELINE in issue["description"]
    assert "type::chore" in issue["labels"]
    assert "start it with `Triage:`" in issue["description"]


def test_a_second_failing_run_comments_instead_of_opening_another():
    gitlab = FakeGitLab()
    report(gitlab)
    assert report(gitlab) == "commented"
    [issue] = gitlab.open_for("RUSTSEC-2026-0620")
    assert gitlab.notes[issue["iid"]] == [f"Still failing: {PIPELINE}"]


def test_the_same_advisory_in_another_repository_gets_its_own_issue():
    gitlab = FakeGitLab()
    report(gitlab)
    TRACK.report_finding(gitlab, PROJECT, "RUSTSEC-2026-0620", "vauchi/e2e", PIPELINE)
    assert len(gitlab.open_for("RUSTSEC-2026-0620")) == 1
    assert len(gitlab.open_for("RUSTSEC-2026-0620", "vauchi/e2e")) == 1


def test_a_failed_creation_fails_and_the_next_run_creates():
    gitlab = FakeGitLab(fail_create=True)
    try:
        report(gitlab)
    except TRACK.GitLabError as error:
        assert "HTTP 500" in str(error)
    else:
        raise AssertionError("a failed creation reported success")
    assert gitlab.open_for("RUSTSEC-2026-0620") == []
    gitlab.fail_create = False
    assert report(gitlab) == "created"
    assert len(gitlab.open_for("RUSTSEC-2026-0620")) == 1


def test_after_a_lost_creation_response_the_next_run_comments():
    gitlab = FakeGitLab(lose_create_response=True)
    try:
        report(gitlab)
    except TRACK.GitLabError:
        pass
    else:
        raise AssertionError("a lost creation response reported success")
    gitlab.lose_create_response = False
    assert report(gitlab) == "commented"
    assert len(gitlab.open_for("RUSTSEC-2026-0620")) == 1


def test_concurrent_duplicates_close_in_favour_of_the_oldest():
    gitlab = FakeGitLab()
    marker = TRACK.issue_key("RUSTSEC-2026-0620", REPOSITORY)
    oldest = gitlab.seed("RUSTSEC-2026-0620 in vauchi/cli-display", f"<!-- {marker} -->",
                         created_at="2026-11-30T08:00:00Z")
    newer = gitlab.seed("RUSTSEC-2026-0620 in vauchi/cli-display", f"<!-- {marker} -->",
                        created_at="2026-11-30T08:00:05Z")
    assert report(gitlab) == "commented"
    assert gitlab.open_for("RUSTSEC-2026-0620") == [oldest]
    assert newer["state"] == "closed"
    assert gitlab.notes[newer["iid"]] == [f"Duplicate of #{oldest['iid']}"]
    assert gitlab.notes[oldest["iid"]] == [f"Still failing: {PIPELINE}"]


def test_a_search_hit_without_the_exact_key_is_not_the_issue():
    gitlab = FakeGitLab()
    gitlab.seed("RUSTSEC-2026-0620 in vauchi/cli-display-legacy",
                "<!-- advisory-key: RUSTSEC-2026-0620 vauchi/cli-display-legacy -->")
    assert report(gitlab) == "created"
    assert len(gitlab.open_for("RUSTSEC-2026-0620")) == 1


NOW = datetime(2026, 12, 2, 9, 0, tzinfo=timezone.utc)
ESCALATION = (
    "@owner-handle no `Triage:` comment one day after this finding opened "
    "(ADR-086 item 4); priority raised to high."
)


def open_issue(gitlab, created_at):
    marker = TRACK.issue_key("RUSTSEC-2026-0620", REPOSITORY)
    return gitlab.seed("RUSTSEC-2026-0620 in vauchi/cli-display", f"<!-- {marker} -->",
                       created_at=created_at)


def escalating_report(gitlab):
    return TRACK.report_finding(gitlab, PROJECT, "RUSTSEC-2026-0620", REPOSITORY, PIPELINE,
                                escalate_to="owner-handle", now=NOW)


def test_an_untriaged_finding_older_than_a_day_is_escalated_once():
    gitlab = FakeGitLab()
    issue = open_issue(gitlab, "2026-12-01T08:00:00Z")
    assert escalating_report(gitlab) == "escalated"
    assert issue["labels"] == ["type::chore", "priority::high"]
    assert gitlab.notes[issue["iid"]] == [f"Still failing: {PIPELINE}", ESCALATION]
    assert escalating_report(gitlab) == "commented"
    assert gitlab.notes[issue["iid"]][2:] == [f"Still failing: {PIPELINE}"]


def test_a_finding_younger_than_a_day_is_not_escalated():
    gitlab = FakeGitLab()
    issue = open_issue(gitlab, "2026-12-01T09:30:00Z")
    assert escalating_report(gitlab) == "commented"
    assert issue["labels"] == ["type::chore", "priority::medium"]


def test_a_triage_comment_stops_escalation():
    gitlab = FakeGitLab()
    issue = open_issue(gitlab, "2026-12-01T08:00:00Z")
    gitlab.comment(PROJECT, issue["iid"], "Triage: unreachable, nightly-only backend")
    assert escalating_report(gitlab) == "commented"
    assert issue["labels"] == ["type::chore", "priority::medium"]


def test_a_comment_that_is_not_a_triage_does_not_stop_escalation():
    gitlab = FakeGitLab()
    issue = open_issue(gitlab, "2026-12-01T08:00:00Z")
    gitlab.comment(PROJECT, issue["iid"], "Looking at this tomorrow")
    assert escalating_report(gitlab) == "escalated"


def test_an_api_error_names_its_status():
    def refuse(request, timeout):
        raise urllib.error.HTTPError(request.full_url, 403, "Forbidden", {},
                                     io.BytesIO(b'{"message":"403 Forbidden"}'))

    api = TRACK.GitLabApi("https://gitlab.example/api/v4", "token", opener=refuse)
    try:
        api.open_issues(PROJECT, "advisory-key")
    except TRACK.GitLabError as error:
        assert "HTTP 403" in str(error)
        assert "403 Forbidden" in str(error)
    else:
        raise AssertionError("an HTTP 403 was not reported")


def test_the_api_sends_the_token_and_reads_the_body():
    seen = {}

    class Response(io.BytesIO):
        status = 200

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

    def answer(request, timeout):
        seen["url"] = request.full_url
        seen["token"] = request.get_header("Private-token")
        return Response(b'[{"iid": 7, "description": "x", "state": "opened",'
                        b' "created_at": "2026-11-30T08:00:00Z", "title": "t"}]')

    api = TRACK.GitLabApi("https://gitlab.example/api/v4", "secret", opener=answer)
    assert api.open_issues(PROJECT, "advisory-key: X") == [
        {"iid": 7, "description": "x", "state": "opened",
         "created_at": "2026-11-30T08:00:00Z", "title": "t"}
    ]
    assert seen["token"] == "secret"
    assert seen["url"].startswith(
        "https://gitlab.example/api/v4/projects/vauchi%2Fprivate/issues?"
    )
    assert "state=opened" in seen["url"]


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("advisory-tracking-issue.test: PASS")
